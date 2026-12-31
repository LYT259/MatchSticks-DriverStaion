//! Pure-Rust MSRM v2 wire codec, RoomMeta v2 codec, and BT-SAR fragmenter/reassembler
//! matching `Sources/DSCore/MatchRoomMultilinkProtocol.swift`, `MatchRoomMultilinkCodec.swift`,
//! `MatchRoomMultilinkDiscovery.swift`, `MatchRoomBluetoothSAR.swift`, and `CRC32C.swift`
//! (ADR-0030 & ADR-0031).
//!
//! Prototype transport boundary:
//! - Pure memory framing & validation only; zero robot control, zero safety-gate bypass,
//!   zero remote emergency-reset or force-enable message kinds.
//! - Strict fail-closed decoding: version mismatch (e.g. v1 vs v2), bad CRC32C, non-zero
//!   reserved bits, truncation, trailing bytes, or out-of-range fields are always rejected.

use crate::{clamp_payload_limit, BleTopology};
use serde::{Deserialize, Serialize};
use std::fmt;

pub const MSRM_MAGIC: [u8; 4] = *b"MSRM";
pub const MSRM_V1_VERSION: u8 = 1;
pub const MSRM_V2_VERSION: u8 = 2;
pub const MSRM_HEADER_SIZE: usize = 10;
pub const MSRM_TRAILER_SIZE: usize = 4;
pub const MSRM_MAX_FRAME_SIZE: usize = 1024;
pub const MSRM_MAX_PAYLOAD_SIZE: usize = MSRM_MAX_FRAME_SIZE - MSRM_HEADER_SIZE - MSRM_TRAILER_SIZE;
pub const MSRM_MAX_MEMBERS: usize = 6;
pub const MSRM_MAX_NAME_BYTES: usize = 32;
pub const MSRM_ORDINARY_ENVELOPE_SIZE: usize = 56;
pub const MSRM_HOST_MEMBER_ID: u32 = 1;

pub const MSRM_V2_EMERGENCY_CHANNEL: u8 = 2;
pub const MSRM_V2_EMERGENCY_TYPE: u8 = 1;

pub const BT_SAR_HEADER_SIZE: usize = 4;
pub const BT_SAR_MAX_FRAGMENTS: usize = 64;
pub const BT_SAR_FLAG_START: u8 = 0x01;
pub const BT_SAR_FLAG_END: u8 = 0x02;
pub const BT_SAR_RESERVED_FLAGS_MASK: u8 = 0xFC;
pub const BT_SAR_MIN_PAYLOAD_MTU: usize = 20;
pub const BT_SAR_BOUNDED_BLE_MTU: usize = 185;
pub const BT_SAR_TYPICAL_DLE_MTU: usize = 244;
pub const BT_SAR_MAX_PAYLOAD_MTU: usize = 512;
pub const BT_SAR_DEFAULT_REASSEMBLY_TIMEOUT_MS: u64 = 5_000;

/// Castagnoli CRC32C (`0x82F63B78` reflected), identical to `Sources/DSCore/CRC32C.swift`.
/// Standard check value: `crc32c(b"123456789") == 0xE306_9283`.
pub fn crc32c(bytes: &[u8]) -> u32 {
    const POLY: u32 = 0x82F6_3B78;
    let mut crc: u32 = 0xFFFF_FFFF;
    for &b in bytes {
        crc ^= u32::from(b);
        for _ in 0..8 {
            crc = if (crc & 1) != 0 {
                (crc >> 1) ^ POLY
            } else {
                crc >> 1
            };
        }
    }
    crc ^ 0xFFFF_FFFF
}

/// Relative transmission priority used by the BLE relay scheduler.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub enum FramePriority {
    /// Non-critical bulk data (`Log`, `Diagnostic`): sheddable under backpressure.
    Bulk = 0,
    /// Critical room control / heartbeat / snapshot frames.
    Critical = 1,
    /// Room-wide emergency stop incident: always preempts queued Critical & Bulk frames.
    Emergency = 2,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct MsrmV2Capabilities(pub u8);

impl MsrmV2Capabilities {
    pub const NONE: Self = Self(0);
    pub const MULTILINK: Self = Self(1);
    pub const ROOM_EMERGENCY: Self = Self(2);
    pub const OPTIONAL_STATION: Self = Self(4);
    pub const ALL: Self = Self(7);

    pub fn is_known(self) -> bool {
        (self.0 & !Self::ALL.0) == 0
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[repr(u8)]
pub enum MsrmV2Direction {
    MemberToHost = 0,
    HostToMember = 1,
}

impl MsrmV2Direction {
    pub fn from_u8(raw: u8) -> Option<Self> {
        match raw {
            0 => Some(Self::MemberToHost),
            1 => Some(Self::HostToMember),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[repr(u8)]
pub enum MsrmV2MessageKind {
    Join = 1,
    Rejoin = 2,
    JoinAccept = 3,
    Rejected = 4,
    Heartbeat = 5,
    SafetyState = 6,
    Station = 7,
    Ready = 8,
    Countdown = 9,
    MatchStart = 10,
    Phase = 11,
    Abort = 12,
    Snapshot = 13,
    Log = 14,
    Diagnostic = 15,
}

impl MsrmV2MessageKind {
    pub fn from_u8(raw: u8) -> Option<Self> {
        match raw {
            1 => Some(Self::Join),
            2 => Some(Self::Rejoin),
            3 => Some(Self::JoinAccept),
            4 => Some(Self::Rejected),
            5 => Some(Self::Heartbeat),
            6 => Some(Self::SafetyState),
            7 => Some(Self::Station),
            8 => Some(Self::Ready),
            9 => Some(Self::Countdown),
            10 => Some(Self::MatchStart),
            11 => Some(Self::Phase),
            12 => Some(Self::Abort),
            13 => Some(Self::Snapshot),
            14 => Some(Self::Log),
            15 => Some(Self::Diagnostic),
            _ => None,
        }
    }

    pub fn is_critical(self) -> bool {
        !matches!(self, Self::Log | Self::Diagnostic)
    }

    pub fn priority(self) -> FramePriority {
        if self.is_critical() {
            FramePriority::Critical
        } else {
            FramePriority::Bulk
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[repr(u8)]
pub enum MsrmV2AllianceStation {
    Red1 = 0,
    Red2 = 1,
    Red3 = 2,
    Blue1 = 3,
    Blue2 = 4,
    Blue3 = 5,
}

impl MsrmV2AllianceStation {
    pub fn from_u8(raw: u8) -> Option<Self> {
        match raw {
            0 => Some(Self::Red1),
            1 => Some(Self::Red2),
            2 => Some(Self::Red3),
            3 => Some(Self::Blue1),
            4 => Some(Self::Blue2),
            5 => Some(Self::Blue3),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[repr(u8)]
pub enum MsrmV2Phase {
    Countdown = 0,
    Auto = 1,
    Transition = 2,
    Teleop = 3,
    Finished = 4,
}

impl MsrmV2Phase {
    pub fn from_u8(raw: u8) -> Option<Self> {
        match raw {
            0 => Some(Self::Countdown),
            1 => Some(Self::Auto),
            2 => Some(Self::Transition),
            3 => Some(Self::Teleop),
            4 => Some(Self::Finished),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[repr(u8)]
pub enum MsrmV2RejectReason {
    UnsupportedVersion = 0,
    MissingCapabilities = 1,
    RoomNotFound = 2,
    RoomFull = 3,
    InvalidRequest = 4,
    UnknownMembership = 5,
    StationRequired = 6,
    NotInLobby = 7,
    Forbidden = 8,
    InconsistentState = 9,
}

impl MsrmV2RejectReason {
    pub fn from_u8(raw: u8) -> Option<Self> {
        match raw {
            0 => Some(Self::UnsupportedVersion),
            1 => Some(Self::MissingCapabilities),
            2 => Some(Self::RoomNotFound),
            3 => Some(Self::RoomFull),
            4 => Some(Self::InvalidRequest),
            5 => Some(Self::UnknownMembership),
            6 => Some(Self::StationRequired),
            7 => Some(Self::NotInLobby),
            8 => Some(Self::Forbidden),
            9 => Some(Self::InconsistentState),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[repr(u8)]
pub enum MsrmV2RobotConnection {
    Connected = 0,
    Disconnected = 1,
    Unknown = 2,
}

impl MsrmV2RobotConnection {
    pub fn from_u8(raw: u8) -> Option<Self> {
        match raw {
            0 => Some(Self::Connected),
            1 => Some(Self::Disconnected),
            2 => Some(Self::Unknown),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[repr(u8)]
pub enum MsrmV2RobotLinkKind {
    Ethernet = 0,
    Wifi = 1,
    Unknown = 2,
}

impl MsrmV2RobotLinkKind {
    pub fn from_u8(raw: u8) -> Option<Self> {
        match raw {
            0 => Some(Self::Ethernet),
            1 => Some(Self::Wifi),
            2 => Some(Self::Unknown),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[repr(u8)]
pub enum MsrmV2EmergencyState {
    Latched = 0,
    NotLatched = 1,
    Unknown = 2,
}

impl MsrmV2EmergencyState {
    pub fn from_u8(raw: u8) -> Option<Self> {
        match raw {
            0 => Some(Self::Latched),
            1 => Some(Self::NotLatched),
            2 => Some(Self::Unknown),
            _ => None,
        }
    }
}

/// 128-bit non-zero membership identity (reattach-stable within one room).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct MsrmV2MembershipId(pub [u8; 16]);

impl MsrmV2MembershipId {
    pub fn new(bytes: [u8; 16]) -> Option<Self> {
        if bytes.iter().any(|&b| b != 0) {
            Some(Self(bytes))
        } else {
            None
        }
    }

    pub fn is_valid(&self) -> bool {
        self.0.iter().any(|&b| b != 0)
    }

    pub fn from_test_index(index: u64) -> Self {
        let idx = if index == 0 { 1 } else { index };
        let mut bytes = [0u8; 16];
        bytes[0] = 0x10;
        bytes[6] = 0x40;
        bytes[8] = 0x80;
        let low = idx.to_be_bytes();
        bytes[10..16].copy_from_slice(&low[2..8]);
        Self(bytes)
    }
}

/// 6-digit ASCII room code (leading zeros preserved).
pub fn is_valid_room_code(code: &str) -> bool {
    code.len() == 6 && code.bytes().all(|b| b.is_ascii_digit())
}

/// Strict display name validation matching `MatchRoomText.isValidName`.
pub fn is_valid_display_name(name: &str) -> bool {
    if name.is_empty() || name.len() > MSRM_MAX_NAME_BYTES {
        return false;
    }
    let mut chars = name.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    let last = name.chars().next_back().unwrap_or(first);
    if first.is_whitespace() || last.is_whitespace() {
        return false;
    }
    !name
        .chars()
        .any(|c| c.is_control() || c == '\u{2028}' || c == '\u{2029}')
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct MsrmV2MessageKey {
    pub room_id: u64,
    pub sender_id: u32,
    pub membership_id: MsrmV2MembershipId,
    pub attachment_id: u64,
    pub message_id: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct MsrmV2StationAssignment {
    pub member_id: u32,
    pub station: Option<MsrmV2AllianceStation>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct MsrmV2State {
    pub revision: u64,
    pub fingerprint: u32,
    pub match_id: Option<u32>,
    pub assignments: Vec<MsrmV2StationAssignment>,
    pub ready_members: Vec<u32>,
    pub participants: Vec<u32>,
    pub phase: Option<MsrmV2Phase>,
}

impl MsrmV2State {
    pub fn initial(member_ids: &[u32], revision: u64) -> Option<Self> {
        let mut sorted = member_ids.to_vec();
        sorted.sort_unstable();
        if sorted.is_empty() || sorted.len() > MSRM_MAX_MEMBERS || sorted[0] != MSRM_HOST_MEMBER_ID
        {
            return None;
        }
        if !strictly_sorted(&sorted) {
            return None;
        }
        let state = Self {
            revision,
            fingerprint: 0,
            match_id: None,
            assignments: sorted
                .into_iter()
                .map(|member_id| MsrmV2StationAssignment {
                    member_id,
                    station: None,
                })
                .collect(),
            ready_members: Vec::new(),
            participants: Vec::new(),
            phase: None,
        };
        state.sealed()
    }

    pub fn canonical_encoding(&self) -> Option<Vec<u8>> {
        if self.assignments.len() > MSRM_MAX_MEMBERS
            || self.ready_members.len() > MSRM_MAX_MEMBERS
            || self.participants.len() > MSRM_MAX_MEMBERS
        {
            return None;
        }
        let mut out = Vec::with_capacity(64);
        out.extend_from_slice(&self.match_id.unwrap_or(0).to_be_bytes());
        out.push(self.assignments.len() as u8);
        for a in &self.assignments {
            out.extend_from_slice(&a.member_id.to_be_bytes());
            out.push(a.station.map(|s| s as u8).unwrap_or(0xFF));
        }
        out.push(self.ready_members.len() as u8);
        for &m in &self.ready_members {
            out.extend_from_slice(&m.to_be_bytes());
        }
        out.push(self.participants.len() as u8);
        for &m in &self.participants {
            out.extend_from_slice(&m.to_be_bytes());
        }
        out.push(self.phase.map(|p| p as u8).unwrap_or(0xFF));
        Some(out)
    }

    pub fn calculated_fingerprint(&self) -> Option<u32> {
        self.canonical_encoding().map(|bytes| crc32c(&bytes))
    }

    pub fn sealed(mut self) -> Option<Self> {
        self.fingerprint = self.calculated_fingerprint()?;
        Some(self)
    }

    pub fn is_valid(&self) -> bool {
        if self.assignments.is_empty() || self.assignments.len() > MSRM_MAX_MEMBERS {
            return false;
        }
        if self.assignments[0].member_id != MSRM_HOST_MEMBER_ID {
            return false;
        }
        let assign_ids: Vec<u32> = self.assignments.iter().map(|a| a.member_id).collect();
        if !strictly_sorted(&assign_ids) {
            return false;
        }
        let mut used_stations = [false; 6];
        for a in &self.assignments {
            if let Some(st) = a.station {
                let idx = st as usize;
                if used_stations[idx] {
                    return false;
                }
                used_stations[idx] = true;
            }
        }
        if !strictly_sorted(&self.ready_members) || !strictly_sorted(&self.participants) {
            return false;
        }
        let is_assigned = |id: u32| {
            self.assignments
                .iter()
                .any(|a| a.member_id == id && a.station.is_some())
        };
        if !self.ready_members.iter().all(|&id| is_assigned(id))
            || !self.participants.iter().all(|&id| is_assigned(id))
        {
            return false;
        }
        if !self.ready_members.is_empty() && self.phase.is_some() {
            return false;
        }
        match (self.match_id, self.phase) {
            (None, None) => {
                if !self.participants.is_empty() {
                    return false;
                }
            }
            (Some(id), Some(_)) => {
                if id == 0 || !self.participants.contains(&MSRM_HOST_MEMBER_ID) {
                    return false;
                }
            }
            _ => return false,
        }
        self.calculated_fingerprint() == Some(self.fingerprint)
    }
}

fn strictly_sorted(values: &[u32]) -> bool {
    values.windows(2).all(|w| w[0] < w[1])
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct MsrmV2Join {
    pub room_code: String,
    pub display_name: String,
    pub capabilities: MsrmV2Capabilities,
    pub membership_id: MsrmV2MembershipId,
    pub attachment_id: u64,
}

impl MsrmV2Join {
    pub fn is_well_formed(&self) -> bool {
        is_valid_room_code(&self.room_code)
            && is_valid_display_name(&self.display_name)
            && self.capabilities == MsrmV2Capabilities::ALL
            && self.membership_id.is_valid()
            && self.attachment_id != 0
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct MsrmV2JoinAccept {
    pub member_id: u32,
    pub membership_id: MsrmV2MembershipId,
    pub attachment_id: u64,
    pub capabilities: MsrmV2Capabilities,
    pub state: MsrmV2State,
}

impl MsrmV2JoinAccept {
    pub fn is_well_formed(&self) -> bool {
        self.member_id > MSRM_HOST_MEMBER_ID
            && self.membership_id.is_valid()
            && self.attachment_id != 0
            && self.capabilities == MsrmV2Capabilities::ALL
            && self.state.is_valid()
            && self
                .state
                .assignments
                .iter()
                .any(|a| a.member_id == self.member_id)
            && !self.state.ready_members.contains(&self.member_id)
            && !self.state.participants.contains(&self.member_id)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct MsrmV2Rejection {
    pub target_member_id: u32,
    pub target_membership_id: MsrmV2MembershipId,
    pub target_attachment_id: u64,
    pub request_message_id: u64,
    pub request_kind: MsrmV2MessageKind,
    pub reason: MsrmV2RejectReason,
}

impl MsrmV2Rejection {
    pub fn is_well_formed(&self) -> bool {
        self.target_membership_id.is_valid()
            && self.target_attachment_id != 0
            && self.request_message_id != 0
            && (self.request_kind == MsrmV2MessageKind::Join || self.target_member_id != 0)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct MsrmV2Heartbeat {
    pub attachment_id: u64,
    pub sequence: u64,
    pub echo_attachment_id: Option<u64>,
    pub echo_sequence: Option<u64>,
    pub revision: u64,
    pub state_fingerprint: u32,
}

impl MsrmV2Heartbeat {
    pub fn is_well_formed(&self) -> bool {
        if self.attachment_id == 0 || self.sequence == 0 {
            return false;
        }
        match (self.echo_attachment_id, self.echo_sequence) {
            (None, None) => true,
            (Some(a), Some(s)) => a != 0 && s != 0,
            _ => false,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct MsrmV2SafetyReport {
    pub robot_connection: MsrmV2RobotConnection,
    pub robot_link_kind: MsrmV2RobotLinkKind,
    pub emergency: MsrmV2EmergencyState,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct MsrmV2Incident {
    pub room_id: u64,
    pub origin_member_id: u32,
    pub origin_membership_id: MsrmV2MembershipId,
    pub incident_sequence: u64,
}

impl MsrmV2Incident {
    pub fn is_well_formed(&self) -> bool {
        self.room_id != 0
            && self.origin_member_id != 0
            && self.origin_membership_id.is_valid()
            && self.incident_sequence != 0
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum MsrmV2Body {
    Join(MsrmV2Join),
    JoinAccept(MsrmV2JoinAccept),
    Rejection(MsrmV2Rejection),
    Heartbeat(MsrmV2Heartbeat),
    State(MsrmV2State),
    ReadyRequest(bool),
    SafetyReport(MsrmV2SafetyReport),
    Data(Vec<u8>),
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct MsrmV2Message {
    pub direction: MsrmV2Direction,
    pub key: MsrmV2MessageKey,
    pub kind: MsrmV2MessageKind,
    pub revision: u64,
    pub state_fingerprint: u32,
    pub body: MsrmV2Body,
}

impl MsrmV2Message {
    fn matches_envelope(&self, state: &MsrmV2State) -> bool {
        state.is_valid()
            && state.revision == self.revision
            && state.fingerprint == self.state_fingerprint
    }

    fn is_host_event(&self) -> bool {
        self.direction == MsrmV2Direction::HostToMember
            && self.key.sender_id == MSRM_HOST_MEMBER_ID
            && self.key.room_id != 0
    }

    pub fn is_well_formed(&self) -> bool {
        if !self.key.membership_id.is_valid()
            || self.key.attachment_id == 0
            || self.key.message_id == 0
        {
            return false;
        }
        if self.direction == MsrmV2Direction::HostToMember
            && self.key.sender_id != MSRM_HOST_MEMBER_ID
        {
            return false;
        }
        if self.kind != MsrmV2MessageKind::Join
            && self.direction == MsrmV2Direction::MemberToHost
            && self.key.sender_id <= MSRM_HOST_MEMBER_ID
        {
            return false;
        }
        match self.kind {
            MsrmV2MessageKind::Join => match &self.body {
                MsrmV2Body::Join(join) => {
                    self.direction == MsrmV2Direction::MemberToHost
                        && self.key.sender_id == 0
                        && self.revision == 0
                        && self.state_fingerprint == 0
                        && join.is_well_formed()
                        && join.membership_id == self.key.membership_id
                        && join.attachment_id == self.key.attachment_id
                }
                _ => false,
            },
            MsrmV2MessageKind::Rejoin => match &self.body {
                MsrmV2Body::Join(join) => {
                    self.direction == MsrmV2Direction::MemberToHost
                        && self.key.room_id != 0
                        && self.key.sender_id > MSRM_HOST_MEMBER_ID
                        && self.revision == 0
                        && self.state_fingerprint == 0
                        && join.is_well_formed()
                        && join.membership_id == self.key.membership_id
                        && join.attachment_id == self.key.attachment_id
                }
                _ => false,
            },
            MsrmV2MessageKind::JoinAccept => match &self.body {
                MsrmV2Body::JoinAccept(accept) => {
                    self.is_host_event()
                        && accept.is_well_formed()
                        && self.matches_envelope(&accept.state)
                }
                _ => false,
            },
            MsrmV2MessageKind::Rejected => match &self.body {
                MsrmV2Body::Rejection(rej) => {
                    self.direction == MsrmV2Direction::HostToMember
                        && self.key.sender_id == MSRM_HOST_MEMBER_ID
                        && rej.is_well_formed()
                        && (self.key.room_id != 0
                            || (rej.reason == MsrmV2RejectReason::RoomNotFound
                                && rej.request_kind == MsrmV2MessageKind::Join))
                }
                _ => false,
            },
            MsrmV2MessageKind::Heartbeat => match &self.body {
                MsrmV2Body::Heartbeat(hb) => {
                    self.key.room_id != 0
                        && self.key.sender_id != 0
                        && hb.is_well_formed()
                        && hb.attachment_id == self.key.attachment_id
                        && hb.revision == self.revision
                        && hb.state_fingerprint == self.state_fingerprint
                }
                _ => false,
            },
            MsrmV2MessageKind::SafetyState => match (&self.direction, &self.body) {
                (MsrmV2Direction::MemberToHost, MsrmV2Body::SafetyReport(_)) => {
                    self.key.room_id != 0 && self.key.sender_id != 0
                }
                (MsrmV2Direction::HostToMember, MsrmV2Body::State(state)) => {
                    self.is_host_event() && self.matches_envelope(state)
                }
                _ => false,
            },
            MsrmV2MessageKind::Ready => match (&self.direction, &self.body) {
                (MsrmV2Direction::MemberToHost, MsrmV2Body::ReadyRequest(_)) => {
                    self.key.room_id != 0 && self.key.sender_id != 0
                }
                (MsrmV2Direction::HostToMember, MsrmV2Body::State(state)) => {
                    self.is_host_event() && state.phase.is_none() && self.matches_envelope(state)
                }
                _ => false,
            },
            MsrmV2MessageKind::Station => match &self.body {
                MsrmV2Body::State(state) => {
                    self.is_host_event() && state.phase.is_none() && self.matches_envelope(state)
                }
                _ => false,
            },
            MsrmV2MessageKind::Countdown => match &self.body {
                MsrmV2Body::State(state) => {
                    self.is_host_event()
                        && state.phase == Some(MsrmV2Phase::Countdown)
                        && self.matches_envelope(state)
                }
                _ => false,
            },
            MsrmV2MessageKind::MatchStart => match &self.body {
                MsrmV2Body::State(state) => {
                    self.is_host_event()
                        && state.phase == Some(MsrmV2Phase::Auto)
                        && self.matches_envelope(state)
                }
                _ => false,
            },
            MsrmV2MessageKind::Phase => match &self.body {
                MsrmV2Body::State(state) => {
                    self.is_host_event()
                        && matches!(
                            state.phase,
                            Some(MsrmV2Phase::Auto | MsrmV2Phase::Transition | MsrmV2Phase::Teleop)
                        )
                        && self.matches_envelope(state)
                }
                _ => false,
            },
            MsrmV2MessageKind::Abort => match &self.body {
                MsrmV2Body::State(state) => {
                    self.is_host_event()
                        && state.phase == Some(MsrmV2Phase::Finished)
                        && self.matches_envelope(state)
                }
                _ => false,
            },
            MsrmV2MessageKind::Snapshot => match &self.body {
                MsrmV2Body::State(state) => self.is_host_event() && self.matches_envelope(state),
                _ => false,
            },
            MsrmV2MessageKind::Log | MsrmV2MessageKind::Diagnostic => match &self.body {
                MsrmV2Body::Data(_) => self.key.room_id != 0 && self.key.sender_id != 0,
                _ => false,
            },
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum MsrmV2Frame {
    Ordinary(MsrmV2Message),
    Emergency(MsrmV2Incident),
}

impl MsrmV2Frame {
    pub fn priority(&self) -> FramePriority {
        match self {
            Self::Emergency(_) => FramePriority::Emergency,
            Self::Ordinary(msg) => msg.kind.priority(),
        }
    }

    pub fn encode(&self) -> Result<Vec<u8>, MsrmV2EncodeError> {
        encode_msrm_v2(self)
    }

    pub fn decode(data: &[u8]) -> Result<Self, MsrmV2DecodeError> {
        decode_msrm_v2(data)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MsrmV2EncodeError {
    Malformed,
    TooLarge(usize),
}

impl fmt::Display for MsrmV2EncodeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Malformed => write!(f, "malformed MSRM v2 frame"),
            Self::TooLarge(n) => write!(f, "MSRM v2 payload too large ({n} bytes)"),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MsrmV2DecodeError {
    NotARoomFrame,
    Truncated,
    TooLarge(usize),
    TrailingBytes,
    ChecksumMismatch,
    UnsupportedVersion(u8),
    ReservedBitsSet,
    UnknownMessageType { kind: u8, msg_type: u8 },
    InvalidField(&'static str),
}

impl fmt::Display for MsrmV2DecodeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NotARoomFrame => write!(f, "not an MSRM room frame"),
            Self::Truncated => write!(f, "truncated MSRM v2 frame"),
            Self::TooLarge(n) => write!(f, "declared MSRM v2 payload too large ({n} bytes)"),
            Self::TrailingBytes => write!(f, "trailing bytes after MSRM v2 frame"),
            Self::ChecksumMismatch => write!(f, "MSRM v2 CRC32C mismatch"),
            Self::UnsupportedVersion(v) => write!(f, "unsupported MSRM version {v}"),
            Self::ReservedBitsSet => write!(f, "MSRM v2 reserved header bits set"),
            Self::UnknownMessageType { kind, msg_type } => {
                write!(f, "unknown MSRM v2 type (channel={kind}, type={msg_type})")
            }
            Self::InvalidField(name) => write!(f, "invalid MSRM v2 field: {name}"),
        }
    }
}

/// Inspect the wire version field of a raw `MSRM` buffer without decoding the body.
pub fn inspect_msrm_version(data: &[u8]) -> Option<u8> {
    if data.len() >= 5 && data[0..4] == MSRM_MAGIC {
        Some(data[4])
    } else {
        None
    }
}

pub fn encode_msrm_v2(frame: &MsrmV2Frame) -> Result<Vec<u8>, MsrmV2EncodeError> {
    let mut header_and_payload = Vec::with_capacity(128);
    header_and_payload.extend_from_slice(&MSRM_MAGIC);
    header_and_payload.push(MSRM_V2_VERSION);

    let payload = match frame {
        MsrmV2Frame::Ordinary(msg) => {
            if !msg.is_well_formed() {
                return Err(MsrmV2EncodeError::Malformed);
            }
            header_and_payload.push(msg.direction as u8);
            header_and_payload.push(msg.kind as u8);
            encode_ordinary_payload(msg)?
        }
        MsrmV2Frame::Emergency(incident) => {
            if !incident.is_well_formed() {
                return Err(MsrmV2EncodeError::Malformed);
            }
            header_and_payload.push(MSRM_V2_EMERGENCY_CHANNEL);
            header_and_payload.push(MSRM_V2_EMERGENCY_TYPE);
            let mut body = Vec::with_capacity(36);
            body.extend_from_slice(&incident.room_id.to_be_bytes());
            body.extend_from_slice(&incident.origin_member_id.to_be_bytes());
            body.extend_from_slice(&incident.origin_membership_id.0);
            body.extend_from_slice(&incident.incident_sequence.to_be_bytes());
            body
        }
    };

    if payload.len() > MSRM_MAX_PAYLOAD_SIZE {
        return Err(MsrmV2EncodeError::TooLarge(payload.len()));
    }
    header_and_payload.push(0); // reserved flags byte
    header_and_payload.extend_from_slice(&(payload.len() as u16).to_be_bytes());
    header_and_payload.extend_from_slice(&payload);
    let checksum = crc32c(&header_and_payload);
    header_and_payload.extend_from_slice(&checksum.to_be_bytes());
    Ok(header_and_payload)
}

fn encode_ordinary_payload(msg: &MsrmV2Message) -> Result<Vec<u8>, MsrmV2EncodeError> {
    let mut out = Vec::with_capacity(MSRM_ORDINARY_ENVELOPE_SIZE + 64);
    out.extend_from_slice(&msg.key.room_id.to_be_bytes());
    out.extend_from_slice(&msg.key.sender_id.to_be_bytes());
    out.extend_from_slice(&msg.key.membership_id.0);
    out.extend_from_slice(&msg.key.attachment_id.to_be_bytes());
    out.extend_from_slice(&msg.key.message_id.to_be_bytes());
    out.extend_from_slice(&msg.revision.to_be_bytes());
    out.extend_from_slice(&msg.state_fingerprint.to_be_bytes());
    match &msg.body {
        MsrmV2Body::Join(join) => {
            out.extend_from_slice(join.room_code.as_bytes());
            let name_bytes = join.display_name.as_bytes();
            out.push(name_bytes.len() as u8);
            out.extend_from_slice(name_bytes);
            out.push(join.capabilities.0);
            out.extend_from_slice(&join.membership_id.0);
            out.extend_from_slice(&join.attachment_id.to_be_bytes());
        }
        MsrmV2Body::JoinAccept(accept) => {
            out.extend_from_slice(&accept.member_id.to_be_bytes());
            out.extend_from_slice(&accept.membership_id.0);
            out.extend_from_slice(&accept.attachment_id.to_be_bytes());
            out.push(accept.capabilities.0);
            encode_state_into(&accept.state, &mut out)?;
        }
        MsrmV2Body::Rejection(rej) => {
            out.extend_from_slice(&rej.target_member_id.to_be_bytes());
            out.extend_from_slice(&rej.target_membership_id.0);
            out.extend_from_slice(&rej.target_attachment_id.to_be_bytes());
            out.extend_from_slice(&rej.request_message_id.to_be_bytes());
            out.push(rej.request_kind as u8);
            out.push(rej.reason as u8);
        }
        MsrmV2Body::Heartbeat(hb) => {
            out.extend_from_slice(&hb.attachment_id.to_be_bytes());
            out.extend_from_slice(&hb.sequence.to_be_bytes());
            out.extend_from_slice(&hb.echo_attachment_id.unwrap_or(0).to_be_bytes());
            out.extend_from_slice(&hb.echo_sequence.unwrap_or(0).to_be_bytes());
            out.extend_from_slice(&hb.revision.to_be_bytes());
            out.extend_from_slice(&hb.state_fingerprint.to_be_bytes());
        }
        MsrmV2Body::State(state) => {
            encode_state_into(state, &mut out)?;
        }
        MsrmV2Body::ReadyRequest(ready) => {
            out.push(u8::from(*ready));
        }
        MsrmV2Body::SafetyReport(report) => {
            out.push(report.robot_connection as u8);
            out.push(report.robot_link_kind as u8);
            out.push(report.emergency as u8);
        }
        MsrmV2Body::Data(data) => {
            out.extend_from_slice(data);
        }
    }
    Ok(out)
}

fn encode_state_into(state: &MsrmV2State, out: &mut Vec<u8>) -> Result<(), MsrmV2EncodeError> {
    let canonical = state
        .canonical_encoding()
        .ok_or(MsrmV2EncodeError::Malformed)?;
    out.extend_from_slice(&state.revision.to_be_bytes());
    out.extend_from_slice(&state.fingerprint.to_be_bytes());
    out.extend_from_slice(&canonical);
    Ok(())
}

struct PayloadReader<'a> {
    bytes: &'a [u8],
    offset: usize,
}

impl<'a> PayloadReader<'a> {
    fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, offset: 0 }
    }

    fn is_exhausted(&self) -> bool {
        self.offset == self.bytes.len()
    }

    fn remaining(&self) -> usize {
        self.bytes.len().saturating_sub(self.offset)
    }

    fn take(&mut self, count: usize) -> Result<&'a [u8], MsrmV2DecodeError> {
        let end = self
            .offset
            .checked_add(count)
            .ok_or(MsrmV2DecodeError::Truncated)?;
        if end > self.bytes.len() {
            return Err(MsrmV2DecodeError::Truncated);
        }
        let slice = &self.bytes[self.offset..end];
        self.offset = end;
        Ok(slice)
    }

    fn u8(&mut self) -> Result<u8, MsrmV2DecodeError> {
        Ok(self.take(1)?[0])
    }

    fn u32(&mut self) -> Result<u32, MsrmV2DecodeError> {
        let b = self.take(4)?;
        Ok(u32::from_be_bytes([b[0], b[1], b[2], b[3]]))
    }

    fn u64(&mut self) -> Result<u64, MsrmV2DecodeError> {
        let b = self.take(8)?;
        Ok(u64::from_be_bytes([
            b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
        ]))
    }

    fn membership(&mut self) -> Result<MsrmV2MembershipId, MsrmV2DecodeError> {
        let b = self.take(16)?;
        let mut raw = [0u8; 16];
        raw.copy_from_slice(b);
        MsrmV2MembershipId::new(raw).ok_or(MsrmV2DecodeError::InvalidField("membershipID"))
    }

    fn capabilities(&mut self) -> Result<MsrmV2Capabilities, MsrmV2DecodeError> {
        let caps = MsrmV2Capabilities(self.u8()?);
        if !caps.is_known() {
            return Err(MsrmV2DecodeError::InvalidField("capabilities"));
        }
        Ok(caps)
    }

    fn display_name(&mut self) -> Result<String, MsrmV2DecodeError> {
        let count = usize::from(self.u8()?);
        if count == 0 || count > MSRM_MAX_NAME_BYTES {
            return Err(MsrmV2DecodeError::InvalidField("displayName"));
        }
        let raw = self.take(count)?;
        let text =
            std::str::from_utf8(raw).map_err(|_| MsrmV2DecodeError::InvalidField("displayName"))?;
        if !is_valid_display_name(text) {
            return Err(MsrmV2DecodeError::InvalidField("displayName"));
        }
        Ok(text.to_owned())
    }

    fn members(&mut self) -> Result<Vec<u32>, MsrmV2DecodeError> {
        let count = usize::from(self.u8()?);
        if count > MSRM_MAX_MEMBERS {
            return Err(MsrmV2DecodeError::InvalidField("members"));
        }
        let mut out = Vec::with_capacity(count);
        for _ in 0..count {
            out.push(self.u32()?);
        }
        Ok(out)
    }

    fn state(&mut self) -> Result<MsrmV2State, MsrmV2DecodeError> {
        let revision = self.u64()?;
        let fingerprint = self.u32()?;
        let match_raw = self.u32()?;
        let assignment_count = usize::from(self.u8()?);
        if assignment_count > MSRM_MAX_MEMBERS {
            return Err(MsrmV2DecodeError::InvalidField("assignments"));
        }
        let mut assignments = Vec::with_capacity(assignment_count);
        for _ in 0..assignment_count {
            let member_id = self.u32()?;
            let raw_station = self.u8()?;
            let station = if raw_station == 0xFF {
                None
            } else {
                Some(
                    MsrmV2AllianceStation::from_u8(raw_station)
                        .ok_or(MsrmV2DecodeError::InvalidField("station"))?,
                )
            };
            assignments.push(MsrmV2StationAssignment { member_id, station });
        }
        let ready_members = self.members()?;
        let participants = self.members()?;
        let raw_phase = self.u8()?;
        let phase = if raw_phase == 0xFF {
            None
        } else {
            Some(
                MsrmV2Phase::from_u8(raw_phase).ok_or(MsrmV2DecodeError::InvalidField("phase"))?,
            )
        };
        Ok(MsrmV2State {
            revision,
            fingerprint,
            match_id: if match_raw == 0 {
                None
            } else {
                Some(match_raw)
            },
            assignments,
            ready_members,
            participants,
            phase,
        })
    }
}

pub fn decode_msrm_v2(data: &[u8]) -> Result<MsrmV2Frame, MsrmV2DecodeError> {
    let prefix = &data[..data.len().min(MSRM_MAX_FRAME_SIZE + 1)];
    if prefix.len() < MSRM_HEADER_SIZE + MSRM_TRAILER_SIZE {
        return Err(MsrmV2DecodeError::Truncated);
    }
    if prefix[0..4] != MSRM_MAGIC {
        return Err(MsrmV2DecodeError::NotARoomFrame);
    }
    if prefix[4] != MSRM_V2_VERSION {
        return Err(MsrmV2DecodeError::UnsupportedVersion(prefix[4]));
    }
    let declared = usize::from(u16::from_be_bytes([prefix[8], prefix[9]]));
    if declared > MSRM_MAX_PAYLOAD_SIZE {
        return Err(MsrmV2DecodeError::TooLarge(declared));
    }
    let body_end = MSRM_HEADER_SIZE + declared;
    let total = body_end + MSRM_TRAILER_SIZE;
    if prefix.len() < total {
        return Err(MsrmV2DecodeError::Truncated);
    }
    if prefix.len() != total {
        return Err(MsrmV2DecodeError::TrailingBytes);
    }
    let expected_crc = u32::from_be_bytes([
        prefix[body_end],
        prefix[body_end + 1],
        prefix[body_end + 2],
        prefix[body_end + 3],
    ]);
    if crc32c(&prefix[..body_end]) != expected_crc {
        return Err(MsrmV2DecodeError::ChecksumMismatch);
    }
    if prefix[7] != 0 {
        return Err(MsrmV2DecodeError::ReservedBitsSet);
    }

    let mut reader = PayloadReader::new(&prefix[MSRM_HEADER_SIZE..body_end]);
    match prefix[5] {
        0 | 1 => {
            let direction = MsrmV2Direction::from_u8(prefix[5])
                .ok_or(MsrmV2DecodeError::InvalidField("direction"))?;
            let kind = MsrmV2MessageKind::from_u8(prefix[6]).ok_or(
                MsrmV2DecodeError::UnknownMessageType {
                    kind: prefix[5],
                    msg_type: prefix[6],
                },
            )?;
            let key = MsrmV2MessageKey {
                room_id: reader.u64()?,
                sender_id: reader.u32()?,
                membership_id: reader.membership()?,
                attachment_id: reader.u64()?,
                message_id: reader.u64()?,
            };
            let revision = reader.u64()?;
            let state_fingerprint = reader.u32()?;
            let body = decode_body(kind, direction, &mut reader)?;
            if !reader.is_exhausted() {
                return Err(MsrmV2DecodeError::TrailingBytes);
            }
            let message = MsrmV2Message {
                direction,
                key,
                kind,
                revision,
                state_fingerprint,
                body,
            };
            if !message.is_well_formed() {
                return Err(MsrmV2DecodeError::InvalidField("message"));
            }
            Ok(MsrmV2Frame::Ordinary(message))
        }
        MSRM_V2_EMERGENCY_CHANNEL => {
            if prefix[6] != MSRM_V2_EMERGENCY_TYPE {
                return Err(MsrmV2DecodeError::UnknownMessageType {
                    kind: prefix[5],
                    msg_type: prefix[6],
                });
            }
            let incident = MsrmV2Incident {
                room_id: reader.u64()?,
                origin_member_id: reader.u32()?,
                origin_membership_id: reader.membership()?,
                incident_sequence: reader.u64()?,
            };
            if !reader.is_exhausted() {
                return Err(MsrmV2DecodeError::TrailingBytes);
            }
            if !incident.is_well_formed() {
                return Err(MsrmV2DecodeError::InvalidField("incident"));
            }
            Ok(MsrmV2Frame::Emergency(incident))
        }
        other => Err(MsrmV2DecodeError::UnknownMessageType {
            kind: other,
            msg_type: prefix[6],
        }),
    }
}

fn decode_body(
    kind: MsrmV2MessageKind,
    direction: MsrmV2Direction,
    reader: &mut PayloadReader<'_>,
) -> Result<MsrmV2Body, MsrmV2DecodeError> {
    match kind {
        MsrmV2MessageKind::Join | MsrmV2MessageKind::Rejoin => {
            let code_bytes = reader.take(6)?;
            let room_code = std::str::from_utf8(code_bytes)
                .map_err(|_| MsrmV2DecodeError::InvalidField("roomCode"))?;
            if !is_valid_room_code(room_code) {
                return Err(MsrmV2DecodeError::InvalidField("roomCode"));
            }
            let display_name = reader.display_name()?;
            let capabilities = reader.capabilities()?;
            let membership_id = reader.membership()?;
            let attachment_id = reader.u64()?;
            Ok(MsrmV2Body::Join(MsrmV2Join {
                room_code: room_code.to_owned(),
                display_name,
                capabilities,
                membership_id,
                attachment_id,
            }))
        }
        MsrmV2MessageKind::JoinAccept => {
            let member_id = reader.u32()?;
            let membership_id = reader.membership()?;
            let attachment_id = reader.u64()?;
            let capabilities = reader.capabilities()?;
            let state = reader.state()?;
            Ok(MsrmV2Body::JoinAccept(MsrmV2JoinAccept {
                member_id,
                membership_id,
                attachment_id,
                capabilities,
                state,
            }))
        }
        MsrmV2MessageKind::Rejected => {
            let target_member_id = reader.u32()?;
            let target_membership_id = reader.membership()?;
            let target_attachment_id = reader.u64()?;
            let request_message_id = reader.u64()?;
            let request_kind = MsrmV2MessageKind::from_u8(reader.u8()?)
                .ok_or(MsrmV2DecodeError::InvalidField("rejection"))?;
            let reason = MsrmV2RejectReason::from_u8(reader.u8()?)
                .ok_or(MsrmV2DecodeError::InvalidField("rejection"))?;
            Ok(MsrmV2Body::Rejection(MsrmV2Rejection {
                target_member_id,
                target_membership_id,
                target_attachment_id,
                request_message_id,
                request_kind,
                reason,
            }))
        }
        MsrmV2MessageKind::Heartbeat => {
            let attachment_id = reader.u64()?;
            let sequence = reader.u64()?;
            let echo_att = reader.u64()?;
            let echo_seq = reader.u64()?;
            let revision = reader.u64()?;
            let state_fingerprint = reader.u32()?;
            Ok(MsrmV2Body::Heartbeat(MsrmV2Heartbeat {
                attachment_id,
                sequence,
                echo_attachment_id: if echo_att == 0 { None } else { Some(echo_att) },
                echo_sequence: if echo_seq == 0 { None } else { Some(echo_seq) },
                revision,
                state_fingerprint,
            }))
        }
        MsrmV2MessageKind::SafetyState => {
            if direction == MsrmV2Direction::MemberToHost {
                if reader.remaining() != 3 {
                    return Err(MsrmV2DecodeError::InvalidField("safetyReport"));
                }
                let robot_connection = MsrmV2RobotConnection::from_u8(reader.u8()?)
                    .ok_or(MsrmV2DecodeError::InvalidField("safetyReport"))?;
                let robot_link_kind = MsrmV2RobotLinkKind::from_u8(reader.u8()?)
                    .ok_or(MsrmV2DecodeError::InvalidField("safetyReport"))?;
                let emergency = MsrmV2EmergencyState::from_u8(reader.u8()?)
                    .ok_or(MsrmV2DecodeError::InvalidField("safetyReport"))?;
                Ok(MsrmV2Body::SafetyReport(MsrmV2SafetyReport {
                    robot_connection,
                    robot_link_kind,
                    emergency,
                }))
            } else {
                Ok(MsrmV2Body::State(reader.state()?))
            }
        }
        MsrmV2MessageKind::Station
        | MsrmV2MessageKind::Countdown
        | MsrmV2MessageKind::MatchStart
        | MsrmV2MessageKind::Phase
        | MsrmV2MessageKind::Abort
        | MsrmV2MessageKind::Snapshot => Ok(MsrmV2Body::State(reader.state()?)),
        MsrmV2MessageKind::Ready => {
            if direction == MsrmV2Direction::MemberToHost {
                if reader.remaining() != 1 {
                    return Err(MsrmV2DecodeError::InvalidField("ready"));
                }
                let raw = reader.u8()?;
                if raw > 1 {
                    return Err(MsrmV2DecodeError::InvalidField("ready"));
                }
                Ok(MsrmV2Body::ReadyRequest(raw == 1))
            } else {
                Ok(MsrmV2Body::State(reader.state()?))
            }
        }
        MsrmV2MessageKind::Log | MsrmV2MessageKind::Diagnostic => {
            let len = reader.remaining();
            let raw = reader.take(len)?;
            Ok(MsrmV2Body::Data(raw.to_vec()))
        }
    }
}

// ============================================================================
// RoomMeta v2 (MatchRoomMultilinkBluetoothMeta)
// ============================================================================

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RoomMetaV2 {
    pub topology: BleTopology,
    pub display_name: String,
    pub capabilities: MsrmV2Capabilities,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RoomMetaV2Error {
    Truncated,
    TooLarge(usize),
    UnsupportedVersion(u8),
    ReservedFlagsSet(u8),
    InvalidNameLength(usize),
    InvalidUtf8,
    InvalidDisplayName,
    InvalidCapabilities,
    TrailingBytes,
}

impl RoomMetaV2 {
    pub const VERSION: u8 = 2;
    pub const HEADER_SIZE: usize = 3;
    pub const MAX_ENCODED_SIZE: usize = Self::HEADER_SIZE + MSRM_MAX_NAME_BYTES;

    pub fn encode(&self) -> Result<Vec<u8>, RoomMetaV2Error> {
        if !is_valid_display_name(&self.display_name) {
            return Err(RoomMetaV2Error::InvalidDisplayName);
        }
        if !self.capabilities.is_known() {
            return Err(RoomMetaV2Error::InvalidCapabilities);
        }
        let name = self.display_name.as_bytes();
        let mut out = Vec::with_capacity(Self::HEADER_SIZE + name.len());
        out.push(Self::VERSION);
        out.push((self.topology as u8) | (self.capabilities.0 << 1));
        out.push(name.len() as u8);
        out.extend_from_slice(name);
        Ok(out)
    }

    pub fn decode(data: &[u8]) -> Result<Self, RoomMetaV2Error> {
        if data.len() > Self::MAX_ENCODED_SIZE {
            return Err(RoomMetaV2Error::TooLarge(data.len()));
        }
        if data.len() < Self::HEADER_SIZE {
            return Err(RoomMetaV2Error::Truncated);
        }
        if data[0] != Self::VERSION {
            return Err(RoomMetaV2Error::UnsupportedVersion(data[0]));
        }
        let flags = data[1];
        if (flags & 0xF0) != 0 {
            return Err(RoomMetaV2Error::ReservedFlagsSet(flags));
        }
        let topology =
            BleTopology::from_u8(flags & 0x01).ok_or(RoomMetaV2Error::ReservedFlagsSet(flags))?;
        let capabilities = MsrmV2Capabilities((flags >> 1) & 0x07);
        let name_len = usize::from(data[2]);
        if name_len == 0 || name_len > MSRM_MAX_NAME_BYTES {
            return Err(RoomMetaV2Error::InvalidNameLength(name_len));
        }
        let total = Self::HEADER_SIZE + name_len;
        if data.len() < total {
            return Err(RoomMetaV2Error::Truncated);
        }
        if data.len() != total {
            return Err(RoomMetaV2Error::TrailingBytes);
        }
        let display_name =
            std::str::from_utf8(&data[Self::HEADER_SIZE..total]).map_err(|_| RoomMetaV2Error::InvalidUtf8)?;
        if !is_valid_display_name(display_name) {
            return Err(RoomMetaV2Error::InvalidDisplayName);
        }
        Ok(Self {
            topology,
            display_name: display_name.to_owned(),
            capabilities,
        })
    }
}

// ============================================================================
// BT-SAR Fragmenter & Reassembler (matching MatchRoomBluetoothSAR.swift)
// ============================================================================

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum BtSarError {
    EmptyFrame,
    FrameTooLarge(usize),
    TooManyFragments(usize),
    TruncatedFragment,
    ReservedBitsSet(u8),
    InvalidTotal(u8),
    InvalidFragmentIndex { index: u8, total: u8 },
    InvalidFlags { expected_start: bool, expected_end: bool, actual: u8 },
    UnexpectedFragmentOrder { expected: u8, actual: u8 },
    SequenceMismatch { expected: u8, actual: u8 },
    NotARoomFrame { byte: usize },
    UnsupportedVersion(u8),
    OversizedDeclaredPayload(usize),
    ReassemblyLimitExceeded(usize),
    DeclaredLengthMismatch { expected: usize, actual: usize },
    ReassemblyTimedOut,
    StreamPoisoned,
}

impl fmt::Display for BtSarError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{self:?}")
    }
}

#[derive(Debug, Clone)]
pub struct BtSarFragmenter {
    next_seq: u8,
}

impl BtSarFragmenter {
    pub fn new(initial_seq: u8) -> Self {
        Self {
            next_seq: initial_seq,
        }
    }

    pub fn next_sequence(&self) -> u8 {
        self.next_seq
    }

    /// Split one complete MSRM frame into BT-SAR chunks bounded by `write_payload_limit` (`20..=512`).
    pub fn fragment(
        &mut self,
        frame: &[u8],
        write_payload_limit: usize,
    ) -> Result<Vec<Vec<u8>>, BtSarError> {
        if frame.is_empty() {
            return Err(BtSarError::EmptyFrame);
        }
        if frame.len() > MSRM_MAX_FRAME_SIZE {
            return Err(BtSarError::FrameTooLarge(frame.len()));
        }
        let mtu = clamp_payload_limit(write_payload_limit) as usize;
        let chunk_limit = mtu - BT_SAR_HEADER_SIZE;
        let total = frame.len().div_ceil(chunk_limit);
        if total == 0 || total > BT_SAR_MAX_FRAGMENTS {
            return Err(BtSarError::TooManyFragments(total));
        }

        let seq = self.next_seq;
        self.next_seq = self.next_seq.wrapping_add(1);

        let mut out = Vec::with_capacity(total);
        for index in 0..total {
            let start = index * chunk_limit;
            let end = (start + chunk_limit).min(frame.len());
            let mut flags = 0u8;
            if index == 0 {
                flags |= BT_SAR_FLAG_START;
            }
            if index + 1 == total {
                flags |= BT_SAR_FLAG_END;
            }
            let mut pkt = Vec::with_capacity(BT_SAR_HEADER_SIZE + (end - start));
            pkt.push(flags);
            pkt.push(seq);
            pkt.push(index as u8);
            pkt.push(total as u8);
            pkt.extend_from_slice(&frame[start..end]);
            out.push(pkt);
        }
        Ok(out)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BtSarStep {
    Incomplete,
    Frame(Vec<u8>),
}

/// Fail-closed BT-SAR reassembler matching `MatchRoomBluetoothReassembler` in `DSCore`.
#[derive(Debug, Clone)]
pub struct BtSarReassembler {
    timeout_ms: u64,
    expected_version: u8,
    active_sequence: Option<u8>,
    last_completed_sequence: Option<u8>,
    expected_index: u8,
    expected_total: u8,
    started_at_ms: Option<u64>,
    expected_frame_len: Option<usize>,
    buffer: Vec<u8>,
    poisoned: bool,
}

impl BtSarReassembler {
    pub fn new(timeout_ms: u64, expected_version: u8) -> Self {
        assert!(
            timeout_ms > 0
                && (expected_version == MSRM_V1_VERSION || expected_version == MSRM_V2_VERSION),
            "BT-SAR timeout and version must be valid"
        );
        Self {
            timeout_ms,
            expected_version,
            active_sequence: None,
            last_completed_sequence: None,
            expected_index: 0,
            expected_total: 0,
            started_at_ms: None,
            expected_frame_len: None,
            buffer: Vec::new(),
            poisoned: false,
        }
    }

    pub fn is_mid_frame(&self) -> bool {
        self.active_sequence.is_some()
    }

    pub fn bytes_buffered(&self) -> usize {
        self.buffer.len()
    }

    pub fn is_poisoned(&self) -> bool {
        self.poisoned
    }

    pub fn check_timeout(&mut self, now_ms: u64) -> Option<BtSarError> {
        if self.poisoned {
            return None;
        }
        if let Some(started) = self.started_at_ms {
            if now_ms.saturating_sub(started) >= self.timeout_ms {
                self.poison_state();
                return Some(BtSarError::ReassemblyTimedOut);
            }
        }
        None
    }

    pub fn receive(&mut self, fragment: &[u8], now_ms: u64) -> Result<BtSarStep, BtSarError> {
        if self.poisoned {
            return Err(BtSarError::StreamPoisoned);
        }
        if let Some(started) = self.started_at_ms {
            if now_ms.saturating_sub(started) >= self.timeout_ms {
                return self.poison(BtSarError::ReassemblyTimedOut);
            }
        }
        if fragment.len() <= BT_SAR_HEADER_SIZE {
            return self.poison(BtSarError::TruncatedFragment);
        }

        let flags = fragment[0];
        let seq = fragment[1];
        let frag_idx = fragment[2];
        let total = fragment[3];

        if (flags & BT_SAR_RESERVED_FLAGS_MASK) != 0 {
            return self.poison(BtSarError::ReservedBitsSet(flags));
        }
        if total == 0 || usize::from(total) > BT_SAR_MAX_FRAGMENTS {
            return self.poison(BtSarError::InvalidTotal(total));
        }
        if frag_idx >= total {
            return self.poison(BtSarError::InvalidFragmentIndex {
                index: frag_idx,
                total,
            });
        }

        let want_start = frag_idx == 0;
        let want_end = frag_idx + 1 == total;
        let has_start = (flags & BT_SAR_FLAG_START) != 0;
        let has_end = (flags & BT_SAR_FLAG_END) != 0;
        if has_start != want_start || has_end != want_end {
            return self.poison(BtSarError::InvalidFlags {
                expected_start: want_start,
                expected_end: want_end,
                actual: flags,
            });
        }

        if let Some(active) = self.active_sequence {
            if seq != active {
                return self.poison(BtSarError::SequenceMismatch {
                    expected: active,
                    actual: seq,
                });
            }
            if total != self.expected_total {
                return self.poison(BtSarError::InvalidTotal(total));
            }
            if frag_idx != self.expected_index {
                return self.poison(BtSarError::UnexpectedFragmentOrder {
                    expected: self.expected_index,
                    actual: frag_idx,
                });
            }
        } else {
            if frag_idx != 0 {
                return self.poison(BtSarError::UnexpectedFragmentOrder {
                    expected: 0,
                    actual: frag_idx,
                });
            }
            if let Some(prev) = self.last_completed_sequence {
                let expected_seq = prev.wrapping_add(1);
                if seq != expected_seq {
                    return self.poison(BtSarError::SequenceMismatch {
                        expected: expected_seq,
                        actual: seq,
                    });
                }
            }
            self.active_sequence = Some(seq);
            self.expected_index = 0;
            self.expected_total = total;
            self.started_at_ms = Some(now_ms);
            self.expected_frame_len = None;
            self.buffer.clear();
        }

        let chunk = &fragment[BT_SAR_HEADER_SIZE..];
        let next_count = self.buffer.len() + chunk.len();
        if next_count > MSRM_MAX_FRAME_SIZE {
            return self.poison(BtSarError::ReassemblyLimitExceeded(next_count));
        }
        self.buffer.extend_from_slice(chunk);

        if let Err(err) = self.inspect_room_header() {
            return self.poison(err);
        }
        if let Some(expected_len) = self.expected_frame_len {
            if self.buffer.len() > expected_len {
                return self.poison(BtSarError::ReassemblyLimitExceeded(self.buffer.len()));
            }
        }

        if want_end {
            let min_frame = MSRM_HEADER_SIZE + MSRM_TRAILER_SIZE;
            let Some(expected_len) = self.expected_frame_len else {
                return self.poison(BtSarError::DeclaredLengthMismatch {
                    expected: min_frame,
                    actual: self.buffer.len(),
                });
            };
            if self.buffer.len() != expected_len {
                return self.poison(BtSarError::DeclaredLengthMismatch {
                    expected: expected_len,
                    actual: self.buffer.len(),
                });
            }
            let frame = std::mem::take(&mut self.buffer);
            self.active_sequence = None;
            self.started_at_ms = None;
            self.expected_frame_len = None;
            self.expected_index = 0;
            self.expected_total = 0;
            self.last_completed_sequence = Some(seq);
            return Ok(BtSarStep::Frame(frame));
        }

        self.expected_index = self.expected_index.wrapping_add(1);
        Ok(BtSarStep::Incomplete)
    }

    fn inspect_room_header(&mut self) -> Result<(), BtSarError> {
        if self.expected_frame_len.is_some() {
            return Ok(());
        }
        for (offset, &expected) in MSRM_MAGIC.iter().enumerate() {
            if offset < self.buffer.len() && self.buffer[offset] != expected {
                return Err(BtSarError::NotARoomFrame { byte: offset });
            }
        }
        if self.buffer.len() > MSRM_MAGIC.len() && self.buffer[4] != self.expected_version {
            return Err(BtSarError::UnsupportedVersion(self.buffer[4]));
        }
        if self.buffer.len() >= MSRM_HEADER_SIZE {
            let declared = usize::from(u16::from_be_bytes([self.buffer[8], self.buffer[9]]));
            if declared > MSRM_MAX_PAYLOAD_SIZE {
                return Err(BtSarError::OversizedDeclaredPayload(declared));
            }
            self.expected_frame_len = Some(MSRM_HEADER_SIZE + declared + MSRM_TRAILER_SIZE);
        }
        Ok(())
    }

    fn poison_state(&mut self) {
        self.poisoned = true;
        self.active_sequence = None;
        self.started_at_ms = None;
        self.expected_frame_len = None;
        self.expected_index = 0;
        self.expected_total = 0;
        self.buffer.clear();
        self.buffer.shrink_to_fit();
    }

    fn poison(&mut self, err: BtSarError) -> Result<BtSarStep, BtSarError> {
        self.poison_state();
        Err(err)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hex_bytes(hex: &str) -> Vec<u8> {
        assert_eq!(hex.len() % 2, 0);
        (0..hex.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap())
            .collect()
    }

    #[test]
    fn crc32c_matches_castagnoli_check_value() {
        assert_eq!(crc32c(b"123456789"), 0xE306_9283);
    }

    #[test]
    fn wire_codec_matches_swift_dscore_msrm_v2_golden_vectors() {
        const ROOM_ID: u64 = 0x0123_4567_89AB_CDEF;

        // 1. Swift golden: v1 heartbeat must be rejected by v2 decoder (never downgraded).
        let v1_heartbeat = hex_bytes("4d53524d01000d00000c0123456789abcdef0000000280a87c92");
        assert_eq!(inspect_msrm_version(&v1_heartbeat), Some(1));
        assert_eq!(
            decode_msrm_v2(&v1_heartbeat),
            Err(MsrmV2DecodeError::UnsupportedVersion(1))
        );

        // 2. Swift golden: v2 ordinary Ready frame.
        let ready = MsrmV2Frame::Ordinary(MsrmV2Message {
            direction: MsrmV2Direction::MemberToHost,
            key: MsrmV2MessageKey {
                room_id: ROOM_ID,
                sender_id: 2,
                membership_id: MsrmV2MembershipId::from_test_index(2),
                attachment_id: 1,
                message_id: 1,
            },
            kind: MsrmV2MessageKind::Ready,
            revision: 0,
            state_fingerprint: 0,
            body: MsrmV2Body::ReadyRequest(true),
        });
        let ready_golden = hex_bytes(
            "4d53524d0200080000390123456789abcdef0000000210000000000040008000000000000002\
             00000000000000010000000000000001000000000000000000000000011dd7354f",
        );
        assert_eq!(encode_msrm_v2(&ready).unwrap(), ready_golden);
        assert_eq!(decode_msrm_v2(&ready_golden).unwrap(), ready);
        assert_eq!(ready.priority(), FramePriority::Critical);

        // 3. Swift golden: v2 ordinary Heartbeat frame.
        let heartbeat = MsrmV2Frame::Ordinary(MsrmV2Message {
            direction: MsrmV2Direction::HostToMember,
            key: MsrmV2MessageKey {
                room_id: ROOM_ID,
                sender_id: 1,
                membership_id: MsrmV2MembershipId::from_test_index(1),
                attachment_id: 1,
                message_id: 2,
            },
            kind: MsrmV2MessageKind::Heartbeat,
            revision: 9,
            state_fingerprint: 0xA1B2_C3D4,
            body: MsrmV2Body::Heartbeat(MsrmV2Heartbeat {
                attachment_id: 1,
                sequence: 1,
                echo_attachment_id: None,
                echo_sequence: None,
                revision: 9,
                state_fingerprint: 0xA1B2_C3D4,
            }),
        });
        let heartbeat_golden = hex_bytes(
            "4d53524d0201050000640123456789abcdef0000000110000000000040008000000000000001\
             000000000000000100000000000000020000000000000009a1b2c3d40000000000000001\
             0000000000000001000000000000000000000000000000000000000000000009a1b2c3d401aa3d97",
        );
        assert_eq!(encode_msrm_v2(&heartbeat).unwrap(), heartbeat_golden);
        assert_eq!(decode_msrm_v2(&heartbeat_golden).unwrap(), heartbeat);

        // 4. Swift golden: v2 Emergency Incident frame (channel 2, type 1, 50 bytes total).
        let incident = MsrmV2Frame::Emergency(MsrmV2Incident {
            room_id: ROOM_ID,
            origin_member_id: 2,
            origin_membership_id: MsrmV2MembershipId::from_test_index(2),
            incident_sequence: 1,
        });
        let incident_golden = hex_bytes(
            "4d53524d0202010000240123456789abcdef0000000210000000000040008000000000000002\
             0000000000000001c2732ee8",
        );
        assert_eq!(incident_golden.len(), 50);
        assert_eq!(encode_msrm_v2(&incident).unwrap(), incident_golden);
        assert_eq!(decode_msrm_v2(&incident_golden).unwrap(), incident);
        assert_eq!(incident.priority(), FramePriority::Emergency);

        // 5. Swift golden: RoomMeta v2 (HostCentral + all 3 capability bits + "DS").
        let meta = RoomMetaV2 {
            topology: BleTopology::HostCentral,
            display_name: "DS".to_owned(),
            capabilities: MsrmV2Capabilities::ALL,
        };
        let meta_golden = hex_bytes("020f024453");
        assert_eq!(meta.encode().unwrap(), meta_golden);
        assert_eq!(RoomMetaV2::decode(&meta_golden).unwrap(), meta);
    }

    #[test]
    fn msrm_v2_round_trips_all_kinds_and_enforces_frame_ceiling() {
        const ROOM_ID: u64 = 0x1122_3344_5566_7788;
        let initial = MsrmV2State::initial(&[1, 2], 0).unwrap();
        let mut ready_state = MsrmV2State {
            revision: 4,
            fingerprint: 0,
            match_id: None,
            assignments: vec![
                MsrmV2StationAssignment {
                    member_id: 1,
                    station: Some(MsrmV2AllianceStation::Red1),
                },
                MsrmV2StationAssignment {
                    member_id: 2,
                    station: Some(MsrmV2AllianceStation::Blue1),
                },
            ],
            ready_members: vec![1, 2],
            participants: vec![],
            phase: None,
        }
        .sealed()
        .unwrap();
        assert!(ready_state.is_valid());

        let match_state = |phase: MsrmV2Phase| {
            MsrmV2State {
                revision: 5,
                fingerprint: 0,
                match_id: Some(1),
                assignments: ready_state.assignments.clone(),
                ready_members: vec![],
                participants: vec![1, 2],
                phase: Some(phase),
            }
            .sealed()
            .unwrap()
        };

        let host_key = |msg_id: u64| MsrmV2MessageKey {
            room_id: ROOM_ID,
            sender_id: 1,
            membership_id: MsrmV2MembershipId::from_test_index(1),
            attachment_id: 1,
            message_id: msg_id,
        };
        let member_key = |msg_id: u64| MsrmV2MessageKey {
            room_id: ROOM_ID,
            sender_id: 2,
            membership_id: MsrmV2MembershipId::from_test_index(2),
            attachment_id: 1,
            message_id: msg_id,
        };

        let join_body = MsrmV2Join {
            room_code: "004207".to_owned(),
            display_name: "Driver A".to_owned(),
            capabilities: MsrmV2Capabilities::ALL,
            membership_id: MsrmV2MembershipId::from_test_index(2),
            attachment_id: 1,
        };

        let frames = vec![
            MsrmV2Frame::Ordinary(MsrmV2Message {
                direction: MsrmV2Direction::MemberToHost,
                key: MsrmV2MessageKey {
                    room_id: 0,
                    sender_id: 0,
                    membership_id: MsrmV2MembershipId::from_test_index(2),
                    attachment_id: 1,
                    message_id: 1,
                },
                kind: MsrmV2MessageKind::Join,
                revision: 0,
                state_fingerprint: 0,
                body: MsrmV2Body::Join(join_body.clone()),
            }),
            MsrmV2Frame::Ordinary(MsrmV2Message {
                direction: MsrmV2Direction::MemberToHost,
                key: member_key(2),
                kind: MsrmV2MessageKind::Rejoin,
                revision: 0,
                state_fingerprint: 0,
                body: MsrmV2Body::Join(join_body),
            }),
            MsrmV2Frame::Ordinary(MsrmV2Message {
                direction: MsrmV2Direction::HostToMember,
                key: host_key(3),
                kind: MsrmV2MessageKind::JoinAccept,
                revision: initial.revision,
                state_fingerprint: initial.fingerprint,
                body: MsrmV2Body::JoinAccept(MsrmV2JoinAccept {
                    member_id: 2,
                    membership_id: MsrmV2MembershipId::from_test_index(2),
                    attachment_id: 1,
                    capabilities: MsrmV2Capabilities::ALL,
                    state: initial.clone(),
                }),
            }),
            MsrmV2Frame::Ordinary(MsrmV2Message {
                direction: MsrmV2Direction::HostToMember,
                key: host_key(4),
                kind: MsrmV2MessageKind::Rejected,
                revision: 0,
                state_fingerprint: 0,
                body: MsrmV2Body::Rejection(MsrmV2Rejection {
                    target_member_id: 2,
                    target_membership_id: MsrmV2MembershipId::from_test_index(2),
                    target_attachment_id: 1,
                    request_message_id: 1,
                    request_kind: MsrmV2MessageKind::Ready,
                    reason: MsrmV2RejectReason::StationRequired,
                }),
            }),
            MsrmV2Frame::Ordinary(MsrmV2Message {
                direction: MsrmV2Direction::MemberToHost,
                key: member_key(5),
                kind: MsrmV2MessageKind::SafetyState,
                revision: 0,
                state_fingerprint: 0,
                body: MsrmV2Body::SafetyReport(MsrmV2SafetyReport {
                    robot_connection: MsrmV2RobotConnection::Connected,
                    robot_link_kind: MsrmV2RobotLinkKind::Wifi,
                    emergency: MsrmV2EmergencyState::NotLatched,
                }),
            }),
            MsrmV2Frame::Ordinary(MsrmV2Message {
                direction: MsrmV2Direction::HostToMember,
                key: host_key(6),
                kind: MsrmV2MessageKind::Station,
                revision: initial.revision,
                state_fingerprint: initial.fingerprint,
                body: MsrmV2Body::State(initial.clone()),
            }),
            MsrmV2Frame::Ordinary(MsrmV2Message {
                direction: MsrmV2Direction::HostToMember,
                key: host_key(7),
                kind: MsrmV2MessageKind::Ready,
                revision: ready_state.revision,
                state_fingerprint: ready_state.fingerprint,
                body: MsrmV2Body::State(ready_state.clone()),
            }),
            MsrmV2Frame::Ordinary(MsrmV2Message {
                direction: MsrmV2Direction::HostToMember,
                key: host_key(8),
                kind: MsrmV2MessageKind::Countdown,
                revision: 5,
                state_fingerprint: match_state(MsrmV2Phase::Countdown).fingerprint,
                body: MsrmV2Body::State(match_state(MsrmV2Phase::Countdown)),
            }),
            MsrmV2Frame::Ordinary(MsrmV2Message {
                direction: MsrmV2Direction::HostToMember,
                key: host_key(9),
                kind: MsrmV2MessageKind::MatchStart,
                revision: 5,
                state_fingerprint: match_state(MsrmV2Phase::Auto).fingerprint,
                body: MsrmV2Body::State(match_state(MsrmV2Phase::Auto)),
            }),
            MsrmV2Frame::Ordinary(MsrmV2Message {
                direction: MsrmV2Direction::HostToMember,
                key: host_key(10),
                kind: MsrmV2MessageKind::Phase,
                revision: 5,
                state_fingerprint: match_state(MsrmV2Phase::Teleop).fingerprint,
                body: MsrmV2Body::State(match_state(MsrmV2Phase::Teleop)),
            }),
            MsrmV2Frame::Ordinary(MsrmV2Message {
                direction: MsrmV2Direction::HostToMember,
                key: host_key(11),
                kind: MsrmV2MessageKind::Abort,
                revision: 5,
                state_fingerprint: match_state(MsrmV2Phase::Finished).fingerprint,
                body: MsrmV2Body::State(match_state(MsrmV2Phase::Finished)),
            }),
            MsrmV2Frame::Ordinary(MsrmV2Message {
                direction: MsrmV2Direction::HostToMember,
                key: host_key(12),
                kind: MsrmV2MessageKind::Snapshot,
                revision: initial.revision,
                state_fingerprint: initial.fingerprint,
                body: MsrmV2Body::State(initial),
            }),
            MsrmV2Frame::Ordinary(MsrmV2Message {
                direction: MsrmV2Direction::MemberToHost,
                key: member_key(13),
                kind: MsrmV2MessageKind::Log,
                revision: 0,
                state_fingerprint: 0,
                body: MsrmV2Body::Data(vec![0x5A; 954]),
            }),
            MsrmV2Frame::Ordinary(MsrmV2Message {
                direction: MsrmV2Direction::HostToMember,
                key: host_key(14),
                kind: MsrmV2MessageKind::Diagnostic,
                revision: 0,
                state_fingerprint: 0,
                body: MsrmV2Body::Data(b"diag-telemetry".to_vec()),
            }),
        ];

        for frame in &frames {
            let wire = encode_msrm_v2(frame).expect("frame must encode");
            assert!(wire.len() <= MSRM_MAX_FRAME_SIZE);
            assert_eq!(decode_msrm_v2(&wire).expect("frame must decode"), *frame);
        }

        // Exact 1024-byte ceiling for Log (56B envelope + 954B data + 10B header + 4B CRC = 1024B).
        let max_log = &frames[12];
        assert_eq!(encode_msrm_v2(max_log).unwrap().len(), MSRM_MAX_FRAME_SIZE);
        assert_eq!(max_log.priority(), FramePriority::Bulk);

        // 955B data overflows the shared 1024-byte ceiling and must be rejected.
        let oversized = MsrmV2Frame::Ordinary(MsrmV2Message {
            direction: MsrmV2Direction::MemberToHost,
            key: member_key(15),
            kind: MsrmV2MessageKind::Log,
            revision: 0,
            state_fingerprint: 0,
            body: MsrmV2Body::Data(vec![0x5A; 955]),
        });
        assert!(matches!(
            encode_msrm_v2(&oversized),
            Err(MsrmV2EncodeError::TooLarge(_))
        ));

        // Corrupt CRC and trailing bytes fail closed.
        ready_state.revision = 4;
        let mut wire = encode_msrm_v2(&frames[13]).unwrap();
        wire[12] ^= 0xFF;
        assert_eq!(decode_msrm_v2(&wire), Err(MsrmV2DecodeError::ChecksumMismatch));
        let mut trailing = encode_msrm_v2(&frames[13]).unwrap();
        trailing.push(0x00);
        assert_eq!(decode_msrm_v2(&trailing), Err(MsrmV2DecodeError::TrailingBytes));
    }

    #[test]
    fn bt_sar_round_trips_max_v2_frame_at_185b_and_20b_minimum_mtu() {
        let max_frame = MsrmV2Frame::Ordinary(MsrmV2Message {
            direction: MsrmV2Direction::HostToMember,
            key: MsrmV2MessageKey {
                room_id: 0xDEAD_BEEF,
                sender_id: 1,
                membership_id: MsrmV2MembershipId::from_test_index(1),
                attachment_id: 1,
                message_id: 77,
            },
            kind: MsrmV2MessageKind::Diagnostic,
            revision: 0,
            state_fingerprint: 0,
            body: MsrmV2Body::Data(vec![0xA5; 954]),
        });
        let wire = max_frame.encode().unwrap();
        assert_eq!(wire.len(), 1024);

        for mtu in [20usize, 185, 244, 512] {
            let mut frag = BtSarFragmenter::new(0);
            let mut reasm = BtSarReassembler::new(BT_SAR_DEFAULT_REASSEMBLY_TIMEOUT_MS, MSRM_V2_VERSION);
            let chunks = frag.fragment(&wire, mtu).unwrap();
            assert!(chunks.iter().all(|c| c.len() <= mtu));
            if mtu == 20 {
                assert_eq!(chunks.len(), 64);
            } else if mtu == 185 {
                assert_eq!(chunks.len(), 6);
            }
            let mut rebuilt = None;
            for (i, c) in chunks.iter().enumerate() {
                match reasm.receive(c, (i as u64) * 10).unwrap() {
                    BtSarStep::Incomplete => assert!(i + 1 < chunks.len()),
                    BtSarStep::Frame(f) => {
                        assert_eq!(i + 1, chunks.len());
                        rebuilt = Some(f);
                    }
                }
            }
            assert_eq!(rebuilt.unwrap(), wire);
            assert!(!reasm.is_mid_frame());
            assert_eq!(reasm.bytes_buffered(), 0);
        }
    }

    #[test]
    fn bt_sar_rejects_wrong_version_and_poisons_on_half_frame_timeout() {
        let v1_heartbeat = hex_bytes("4d53524d01000d00000c0123456789abcdef0000000280a87c92");
        let mut frag = BtSarFragmenter::new(0);
        let chunks = frag.fragment(&v1_heartbeat, 20).unwrap();
        let mut v2_reasm = BtSarReassembler::new(5000, MSRM_V2_VERSION);
        assert_eq!(
            v2_reasm.receive(&chunks[0], 100),
            Err(BtSarError::UnsupportedVersion(1))
        );
        assert!(v2_reasm.is_poisoned());
        assert_eq!(v2_reasm.bytes_buffered(), 0);

        // Timeout test on a partial v2 frame.
        let incident = MsrmV2Frame::Emergency(MsrmV2Incident {
            room_id: 99,
            origin_member_id: 2,
            origin_membership_id: MsrmV2MembershipId::from_test_index(2),
            incident_sequence: 1,
        });
        let wire = incident.encode().unwrap();
        let mut frag2 = BtSarFragmenter::new(0);
        let chunks2 = frag2.fragment(&wire, 20).unwrap();
        assert_eq!(chunks2.len(), 4);
        let mut reasm = BtSarReassembler::new(5000, MSRM_V2_VERSION);
        assert_eq!(reasm.receive(&chunks2[0], 1000).unwrap(), BtSarStep::Incomplete);
        assert!(reasm.is_mid_frame());
        assert!(reasm.bytes_buffered() > 0);
        assert_eq!(reasm.check_timeout(5999), None);
        assert_eq!(reasm.check_timeout(6000), Some(BtSarError::ReassemblyTimedOut));
        assert!(reasm.is_poisoned());
        assert_eq!(reasm.bytes_buffered(), 0);
    }
}
