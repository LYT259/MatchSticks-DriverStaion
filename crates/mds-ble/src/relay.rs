//! Pure-Rust MSRM v2 multi-frame BLE relay, priority-queue outbox, slow-peer isolation,
//! and deterministic fault-injection loopback harness (ADR-0030 & ADR-0031).
//!
//! Prototype boundary:
//! - Experimental BLE transport relay only: carries MSRM v2 framed payloads over BT-SAR
//!   chunks (`20..=512B`, including `<= 185B` bounded BLE MTU and `20B` minimum fallback).
//! - Zero robot-control, safety-gate bypass, or remote reset/enable paths.
//! - Does NOT verify physical Windows BLE (`#552`) or real-robot physical safety.

use crate::msrm_v2::{
    crc32c, decode_msrm_v2, encode_msrm_v2, BtSarError, BtSarFragmenter, BtSarReassembler,
    BtSarStep, FramePriority, MsrmV2Body, MsrmV2DecodeError, MsrmV2Direction, MsrmV2EncodeError,
    MsrmV2Frame, MsrmV2Heartbeat, MsrmV2Incident, MsrmV2MembershipId, MsrmV2Message,
    MsrmV2MessageKey, MsrmV2MessageKind, BT_SAR_BOUNDED_BLE_MTU,
    BT_SAR_DEFAULT_REASSEMBLY_TIMEOUT_MS, BT_SAR_MIN_PAYLOAD_MTU, MSRM_MAX_FRAME_SIZE,
    MSRM_V2_VERSION,
};
use crate::{clamp_payload_limit, BleAdapterState, BlePlatformBackend, BleWriteResult};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::fmt;
use std::sync::Mutex;

// ============================================================================
// Bounded Limits & Accounting
// ============================================================================

/// Bounded per-link and global resource limits for `MsrmV2Relay`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RelayLimits {
    pub max_peers: usize,
    pub max_emergency_frames: usize,
    pub max_critical_frames: usize,
    pub max_bulk_frames: usize,
    pub max_total_queued_bytes: usize,
    /// Bytes reserved exclusively for Emergency frames so Bulk/Critical cannot exhaust the buffer.
    pub emergency_reserve_bytes: usize,
    pub send_stall_timeout_ms: u64,
    pub reassembly_timeout_ms: u64,
    pub default_mtu_payload: usize,
    pub max_seen_incidents: usize,
    pub max_seen_ordinary_keys: usize,
}

impl Default for RelayLimits {
    fn default() -> Self {
        Self {
            max_peers: 6,
            max_emergency_frames: 16,
            max_critical_frames: 32,
            max_bulk_frames: 32,
            max_total_queued_bytes: 32 * 1024,
            emergency_reserve_bytes: 4 * 1024,
            send_stall_timeout_ms: 2_000,
            reassembly_timeout_ms: BT_SAR_DEFAULT_REASSEMBLY_TIMEOUT_MS,
            default_mtu_payload: BT_SAR_BOUNDED_BLE_MTU,
            max_seen_incidents: 256,
            max_seen_ordinary_keys: 1024,
        }
    }
}

impl RelayLimits {
    pub fn is_valid(&self) -> bool {
        self.max_peers > 0
            && self.max_emergency_frames > 0
            && self.max_critical_frames > 0
            && self.max_bulk_frames > 0
            && self.max_total_queued_bytes >= MSRM_MAX_FRAME_SIZE * 2
            && self.emergency_reserve_bytes >= 512
            && self.emergency_reserve_bytes < self.max_total_queued_bytes
            && self.send_stall_timeout_ms > 0
            && self.reassembly_timeout_ms > 0
            && (BT_SAR_MIN_PAYLOAD_MTU..=512).contains(&self.default_mtu_payload)
            && self.max_seen_incidents > 0
            && self.max_seen_ordinary_keys > 0
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LinkStats {
    pub generation: u64,
    pub current_mtu: usize,
    pub frames_enqueued_emergency: u64,
    pub frames_enqueued_critical: u64,
    pub frames_enqueued_bulk: u64,
    pub frames_transmitted_emergency: u64,
    pub frames_transmitted_critical: u64,
    pub frames_transmitted_bulk: u64,
    pub frames_received_emergency: u64,
    pub frames_received_ordinary: u64,
    pub fragments_tx: u64,
    pub fragments_rx: u64,
    pub bytes_tx: u64,
    pub bytes_rx: u64,
    pub backpressure_events: u64,
    pub bulk_dropped_backpressure: u64,
    pub bulk_evicted_for_critical: u64,
    pub bulk_evicted_for_emergency: u64,
    pub critical_evicted_for_emergency: u64,
    pub critical_dropped_overflow: u64,
    pub emergency_dropped_overflow: u64,
    pub peak_queued_bytes: usize,
    pub mtu_shrink_events: u64,
    pub stall_drops: u64,
    pub fault_drops: u64,
    pub disconnects: u64,
    pub reconnects: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum PeerDropReason {
    PeerDisconnected,
    WriteUnavailable,
    SendStalled,
    CriticalQueueOverflow,
    MtuExceededInFlight {
        chunk_len: usize,
        current_mtu: usize,
    },
    SarError(BtSarError),
    DecodeError(String),
    ProtocolConflict,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RelayError {
    InvalidLimits,
    MaxPeersReached,
    PeerNotConnected(u64),
    Encode(MsrmV2EncodeError),
    Decode(MsrmV2DecodeError),
}

impl fmt::Display for RelayError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{self:?}")
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum EnqueueOutcome {
    Enqueued,
    BulkDroppedBackpressure,
    CriticalOverflow,
    EmergencyQueueFull,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RelayEvent {
    PeerConnected {
        peer_id: u64,
        generation: u64,
        mtu: usize,
    },
    PeerDropped {
        peer_id: u64,
        generation: u64,
        reason: PeerDropReason,
    },
    BackpressureObserved {
        peer_id: u64,
    },
    MtuUpdated {
        peer_id: u64,
        old_mtu: usize,
        new_mtu: usize,
    },
    EmergencyReceived {
        peer_id: u64,
        incident: MsrmV2Incident,
        duplicate: bool,
    },
    OrdinaryFrameReceived {
        peer_id: u64,
        message: MsrmV2Message,
        duplicate: bool,
    },
    ProtocolConflict {
        peer_id: u64,
        key: MsrmV2MessageKey,
    },
}

// ============================================================================
// Per-Peer Priority Outbox & Link State
// ============================================================================

#[derive(Debug, Clone)]
struct QueuedFrame {
    priority: FramePriority,
    bytes: Vec<u8>,
    enqueued_at_ms: u64,
}

struct InFlightFrame {
    priority: FramePriority,
    frame_bytes: usize,
    enqueued_at_ms: u64,
    fragments: Vec<Vec<u8>>,
    next_index: usize,
}

struct PeerOutbox {
    emergency: VecDeque<QueuedFrame>,
    critical: VecDeque<QueuedFrame>,
    bulk: VecDeque<QueuedFrame>,
    queued_bytes: usize,
    in_flight: Option<InFlightFrame>,
    fragmenter: BtSarFragmenter,
    waiting_write_ready: bool,
}

impl PeerOutbox {
    fn new() -> Self {
        Self {
            emergency: VecDeque::new(),
            critical: VecDeque::new(),
            bulk: VecDeque::new(),
            queued_bytes: 0,
            in_flight: None,
            fragmenter: BtSarFragmenter::new(0),
            waiting_write_ready: false,
        }
    }

    fn total_queued_bytes(&self) -> usize {
        self.queued_bytes
            + self.in_flight.as_ref().map_or(0, |f| f.frame_bytes)
    }

    fn total_queued_frames(&self) -> usize {
        self.emergency.len()
            + self.critical.len()
            + self.bulk.len()
            + usize::from(self.in_flight.is_some())
    }

    fn oldest_enqueued_at(&self) -> Option<u64> {
        let mut oldest = self.in_flight.as_ref().map(|f| f.enqueued_at_ms);
        for candidate in [
            self.emergency.front().map(|f| f.enqueued_at_ms),
            self.critical.front().map(|f| f.enqueued_at_ms),
            self.bulk.front().map(|f| f.enqueued_at_ms),
        ]
        .into_iter()
        .flatten()
        {
            oldest = Some(match oldest {
                Some(cur) => cur.min(candidate),
                None => candidate,
            });
        }
        oldest
    }

    fn is_stalled(&self, now_ms: u64, stall_timeout_ms: u64) -> bool {
        self.oldest_enqueued_at()
            .is_some_and(|t| now_ms.saturating_sub(t) >= stall_timeout_ms)
    }

    fn enqueue(
        &mut self,
        priority: FramePriority,
        bytes: Vec<u8>,
        now_ms: u64,
        limits: &RelayLimits,
        stats: &mut LinkStats,
    ) -> EnqueueOutcome {
        let frame_len = bytes.len();
        let non_emergency_byte_cap = limits
            .max_total_queued_bytes
            .saturating_sub(limits.emergency_reserve_bytes);

        match priority {
            FramePriority::Bulk => {
                if self.bulk.len() >= limits.max_bulk_frames
                    || self.total_queued_bytes() + frame_len > non_emergency_byte_cap
                {
                    stats.bulk_dropped_backpressure += 1;
                    return EnqueueOutcome::BulkDroppedBackpressure;
                }
                self.queued_bytes += frame_len;
                self.bulk.push_back(QueuedFrame {
                    priority,
                    bytes,
                    enqueued_at_ms: now_ms,
                });
                stats.frames_enqueued_bulk += 1;
            }
            FramePriority::Critical => {
                // Shed tail bulk frames if needed to fit Critical within non-emergency cap.
                while self.total_queued_bytes() + frame_len > non_emergency_byte_cap {
                    if let Some(evicted) = self.bulk.pop_back() {
                        self.queued_bytes = self.queued_bytes.saturating_sub(evicted.bytes.len());
                        stats.bulk_evicted_for_critical += 1;
                    } else {
                        break;
                    }
                }
                if self.critical.len() >= limits.max_critical_frames
                    || self.total_queued_bytes() + frame_len > non_emergency_byte_cap
                {
                    stats.critical_dropped_overflow += 1;
                    return EnqueueOutcome::CriticalOverflow;
                }
                self.queued_bytes += frame_len;
                self.critical.push_back(QueuedFrame {
                    priority,
                    bytes,
                    enqueued_at_ms: now_ms,
                });
                stats.frames_enqueued_critical += 1;
            }
            FramePriority::Emergency => {
                // Evict tail bulk frames first, then tail critical frames if total byte budget is tight.
                while self.total_queued_bytes() + frame_len > limits.max_total_queued_bytes {
                    if let Some(evicted) = self.bulk.pop_back() {
                        self.queued_bytes = self.queued_bytes.saturating_sub(evicted.bytes.len());
                        stats.bulk_evicted_for_emergency += 1;
                    } else if let Some(evicted) = self.critical.pop_back() {
                        self.queued_bytes = self.queued_bytes.saturating_sub(evicted.bytes.len());
                        stats.critical_evicted_for_emergency += 1;
                    } else {
                        break;
                    }
                }
                if self.emergency.len() >= limits.max_emergency_frames
                    || self.total_queued_bytes() + frame_len > limits.max_total_queued_bytes
                {
                    stats.emergency_dropped_overflow += 1;
                    return EnqueueOutcome::EmergencyQueueFull;
                }
                self.queued_bytes += frame_len;
                self.emergency.push_back(QueuedFrame {
                    priority,
                    bytes,
                    enqueued_at_ms: now_ms,
                });
                stats.frames_enqueued_emergency += 1;
            }
        }

        let total = self.total_queued_bytes();
        if total > stats.peak_queued_bytes {
            stats.peak_queued_bytes = total;
        }
        EnqueueOutcome::Enqueued
    }

    fn pop_highest_priority(&mut self) -> Option<QueuedFrame> {
        let popped = self
            .emergency
            .pop_front()
            .or_else(|| self.critical.pop_front())
            .or_else(|| self.bulk.pop_front())?;
        self.queued_bytes = self.queued_bytes.saturating_sub(popped.bytes.len());
        Some(popped)
    }

    fn clear(&mut self) {
        self.emergency.clear();
        self.critical.clear();
        self.bulk.clear();
        self.queued_bytes = 0;
        self.in_flight = None;
        self.waiting_write_ready = false;
    }
}

struct PeerLink {
    generation: u64,
    mtu: usize,
    outbox: PeerOutbox,
    reassembler: BtSarReassembler,
}

// ============================================================================
// Bounded Dedup Stores (ADR-0031)
// ============================================================================

struct BoundedIncidentDedup {
    cap: usize,
    order: VecDeque<MsrmV2Incident>,
    set: HashSet<MsrmV2Incident>,
}

impl BoundedIncidentDedup {
    fn new(cap: usize) -> Self {
        Self {
            cap,
            order: VecDeque::new(),
            set: HashSet::new(),
        }
    }

    /// Returns `true` if newly inserted, `false` if duplicate.
    fn record(&mut self, incident: MsrmV2Incident) -> bool {
        if self.set.contains(&incident) {
            return false;
        }
        if self.order.len() >= self.cap {
            if let Some(evicted) = self.order.pop_front() {
                self.set.remove(&evicted);
            }
        }
        self.order.push_back(incident);
        self.set.insert(incident);
        true
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum OrdinaryDedupOutcome {
    Fresh,
    Duplicate,
    Conflict,
}

struct BoundedOrdinaryDedup {
    cap: usize,
    order: VecDeque<MsrmV2MessageKey>,
    map: HashMap<MsrmV2MessageKey, (u32, usize)>,
}

impl BoundedOrdinaryDedup {
    fn new(cap: usize) -> Self {
        Self {
            cap,
            order: VecDeque::new(),
            map: HashMap::new(),
        }
    }

    fn record(&mut self, key: MsrmV2MessageKey, raw_frame: &[u8]) -> OrdinaryDedupOutcome {
        let sig = (crc32c(raw_frame), raw_frame.len());
        if let Some(&existing) = self.map.get(&key) {
            return if existing == sig {
                OrdinaryDedupOutcome::Duplicate
            } else {
                OrdinaryDedupOutcome::Conflict
            };
        }
        if self.order.len() >= self.cap {
            if let Some(evicted) = self.order.pop_front() {
                self.map.remove(&evicted);
            }
        }
        self.order.push_back(key);
        self.map.insert(key, sig);
        OrdinaryDedupOutcome::Fresh
    }
}

// ============================================================================
// MsrmV2Relay
// ============================================================================

/// Multi-peer MSRM v2 BLE frame relay with priority scheduling, per-link backpressure
/// isolation, bounded memory, mid-session MTU adaptation, and fail-closed BT-SAR reassembly.
pub struct MsrmV2Relay {
    limits: RelayLimits,
    next_generation: u64,
    peers: BTreeMap<u64, PeerLink>,
    stats: BTreeMap<u64, LinkStats>,
    seen_incidents: BoundedIncidentDedup,
    seen_ordinary: BoundedOrdinaryDedup,
    events: Vec<RelayEvent>,
}

impl MsrmV2Relay {
    pub fn new(limits: RelayLimits) -> Result<Self, RelayError> {
        if !limits.is_valid() {
            return Err(RelayError::InvalidLimits);
        }
        let max_inc = limits.max_seen_incidents;
        let max_ord = limits.max_seen_ordinary_keys;
        Ok(Self {
            limits,
            next_generation: 1,
            peers: BTreeMap::new(),
            stats: BTreeMap::new(),
            seen_incidents: BoundedIncidentDedup::new(max_inc),
            seen_ordinary: BoundedOrdinaryDedup::new(max_ord),
            events: Vec::new(),
        })
    }

    pub fn limits(&self) -> &RelayLimits {
        &self.limits
    }

    pub fn active_peer_ids(&self) -> Vec<u64> {
        self.peers.keys().copied().collect()
    }

    pub fn is_peer_connected(&self, peer_id: u64) -> bool {
        self.peers.contains_key(&peer_id)
    }

    pub fn peer_generation(&self, peer_id: u64) -> Option<u64> {
        self.peers.get(&peer_id).map(|p| p.generation)
    }

    pub fn peer_queued_bytes(&self, peer_id: u64) -> usize {
        self.peers
            .get(&peer_id)
            .map_or(0, |p| p.outbox.total_queued_bytes())
    }

    pub fn peer_queued_frames(&self, peer_id: u64) -> usize {
        self.peers
            .get(&peer_id)
            .map_or(0, |p| p.outbox.total_queued_frames())
    }

    pub fn peer_reassembly_buffered_bytes(&self, peer_id: u64) -> usize {
        self.peers
            .get(&peer_id)
            .map_or(0, |p| p.reassembler.bytes_buffered())
    }

    pub fn peer_is_mid_reassembly(&self, peer_id: u64) -> bool {
        self.peers
            .get(&peer_id)
            .is_some_and(|p| p.reassembler.is_mid_frame())
    }

    pub fn peer_stats(&self, peer_id: u64) -> Option<&LinkStats> {
        self.stats.get(&peer_id)
    }

    pub fn all_stats(&self) -> &BTreeMap<u64, LinkStats> {
        &self.stats
    }

    pub fn drain_events(&mut self) -> Vec<RelayEvent> {
        std::mem::take(&mut self.events)
    }

    /// Register or reconnect a peer link with a clean `BtSarFragmenter`, `BtSarReassembler`,
    /// and outbox. Guarantees zero stale half-frame leakage from prior generations.
    pub fn on_peer_connected(&mut self, peer_id: u64, mtu_payload: usize) -> Result<u64, RelayError> {
        if self.peers.contains_key(&peer_id) {
            self.drop_peer_internal(peer_id, PeerDropReason::PeerDisconnected, None);
        }
        if self.peers.len() >= self.limits.max_peers {
            return Err(RelayError::MaxPeersReached);
        }
        let mtu = clamp_payload_limit(mtu_payload) as usize;
        let generation = self.next_generation;
        self.next_generation = self.next_generation.saturating_add(1);

        let entry = self.stats.entry(peer_id).or_default();
        if entry.generation > 0 {
            entry.reconnects += 1;
        }
        entry.generation = generation;
        entry.current_mtu = mtu;

        self.peers.insert(
            peer_id,
            PeerLink {
                generation,
                mtu,
                outbox: PeerOutbox::new(),
                reassembler: BtSarReassembler::new(
                    self.limits.reassembly_timeout_ms,
                    MSRM_V2_VERSION,
                ),
            },
        );
        self.events.push(RelayEvent::PeerConnected {
            peer_id,
            generation,
            mtu,
        });
        Ok(generation)
    }

    /// Disconnect a peer and purge all queued frames and partial reassembly buffers.
    pub fn on_peer_disconnected(&mut self, peer_id: u64) {
        self.drop_peer_internal(peer_id, PeerDropReason::PeerDisconnected, None);
    }

    /// Fail-closed adapter state transition: any non-PoweredOn state drops all active peers
    /// and purges every outbox and half-reassembled BT-SAR buffer immediately.
    pub fn on_adapter_state_changed(
        &mut self,
        new_state: BleAdapterState,
        backend: Option<&dyn BlePlatformBackend>,
    ) {
        if new_state == BleAdapterState::PoweredOn {
            return;
        }
        let peer_ids: Vec<u64> = self.peers.keys().copied().collect();
        for peer_id in peer_ids {
            self.drop_peer_internal(peer_id, PeerDropReason::WriteUnavailable, backend);
        }
    }

    /// Generation-guarded ready-to-write signal: ignores stale callbacks from earlier connections.
    pub fn on_ready_to_write_for_generation(&mut self, peer_id: u64, generation: u64) -> bool {
        if let Some(peer) = self.peers.get_mut(&peer_id) {
            if peer.generation == generation {
                peer.outbox.waiting_write_ready = false;
                return true;
            }
        }
        false
    }

    /// Generation-guarded inbound fragment handler: stale fragments from a prior generation
    /// are discarded without touching the active peer's reassembler.
    pub fn on_fragment_for_generation(
        &mut self,
        peer_id: u64,
        generation: u64,
        fragment: &[u8],
        now_ms: u64,
        backend: Option<&dyn BlePlatformBackend>,
    ) -> Option<MsrmV2Frame> {
        if self.peer_generation(peer_id) != Some(generation) {
            return None;
        }
        self.on_fragment(peer_id, fragment, now_ms, backend)
    }

    /// Notify that a peer's negotiated BLE MTU changed mid-session.
    pub fn update_peer_mtu(&mut self, peer_id: u64, new_mtu_payload: usize) {
        let clamped = clamp_payload_limit(new_mtu_payload) as usize;
        if let Some(peer) = self.peers.get_mut(&peer_id) {
            if peer.mtu != clamped {
                let old_mtu = peer.mtu;
                peer.mtu = clamped;
                if let Some(st) = self.stats.get_mut(&peer_id) {
                    st.current_mtu = clamped;
                    if clamped < old_mtu {
                        st.mtu_shrink_events += 1;
                    }
                }
                self.events.push(RelayEvent::MtuUpdated {
                    peer_id,
                    old_mtu,
                    new_mtu: clamped,
                });
            }
        }
    }

    /// Enqueue a validated MSRM v2 frame for one connected peer.
    pub fn enqueue_for_peer(
        &mut self,
        peer_id: u64,
        frame: &MsrmV2Frame,
        now_ms: u64,
    ) -> Result<EnqueueOutcome, RelayError> {
        let encoded = encode_msrm_v2(frame).map_err(RelayError::Encode)?;
        let priority = frame.priority();
        self.enqueue_encoded_for_peer(peer_id, priority, encoded, now_ms)
    }

    /// Enqueue raw wire bytes after strictly validating them as MSRM v2.
    pub fn enqueue_raw_for_peer(
        &mut self,
        peer_id: u64,
        raw_wire: &[u8],
        now_ms: u64,
    ) -> Result<EnqueueOutcome, RelayError> {
        let decoded = decode_msrm_v2(raw_wire).map_err(RelayError::Decode)?;
        self.enqueue_encoded_for_peer(peer_id, decoded.priority(), raw_wire.to_vec(), now_ms)
    }

    /// Broadcast a validated MSRM v2 frame independently to every connected peer.
    pub fn broadcast(
        &mut self,
        frame: &MsrmV2Frame,
        now_ms: u64,
    ) -> Result<BTreeMap<u64, EnqueueOutcome>, RelayError> {
        let encoded = encode_msrm_v2(frame).map_err(RelayError::Encode)?;
        let priority = frame.priority();
        let peer_ids: Vec<u64> = self.peers.keys().copied().collect();
        let mut results = BTreeMap::new();
        for peer_id in peer_ids {
            let outcome =
                self.enqueue_encoded_for_peer(peer_id, priority, encoded.clone(), now_ms)?;
            results.insert(peer_id, outcome);
        }
        Ok(results)
    }

    fn enqueue_encoded_for_peer(
        &mut self,
        peer_id: u64,
        priority: FramePriority,
        bytes: Vec<u8>,
        now_ms: u64,
    ) -> Result<EnqueueOutcome, RelayError> {
        let Some(peer) = self.peers.get_mut(&peer_id) else {
            return Err(RelayError::PeerNotConnected(peer_id));
        };
        let stats = self.stats.entry(peer_id).or_default();
        let outcome = peer
            .outbox
            .enqueue(priority, bytes, now_ms, &self.limits, stats);
        if outcome == EnqueueOutcome::CriticalOverflow {
            self.drop_peer_internal(peer_id, PeerDropReason::CriticalQueueOverflow, None);
        }
        Ok(outcome)
    }

    /// Signal that a backpressured peer is ready to accept the next BLE GATT write/notify.
    pub fn on_ready_to_write(&mut self, peer_id: u64) {
        if let Some(peer) = self.peers.get_mut(&peer_id) {
            peer.outbox.waiting_write_ready = false;
        }
    }

    /// Flush up to `max_chunks_per_peer` BT-SAR chunks per connected peer over `backend`.
    /// Stalled or backpressured peers never block healthy peers in the same flush round.
    pub fn flush_round(
        &mut self,
        backend: &dyn BlePlatformBackend,
        now_ms: u64,
        max_chunks_per_peer: usize,
    ) -> usize {
        if backend.adapter_state() != BleAdapterState::PoweredOn {
            return 0;
        }
        let peer_ids: Vec<u64> = self.peers.keys().copied().collect();
        let mut total_sent = 0usize;

        for peer_id in peer_ids {
            let live_mtu = clamp_payload_limit(backend.negotiated_mtu_payload(peer_id).max(0) as usize)
                as usize;
            self.update_peer_mtu(peer_id, live_mtu);

            let mut sent_for_peer = 0usize;
            while sent_for_peer < max_chunks_per_peer {
                enum StepAction {
                    SendChunk(Vec<u8>),
                    StopPeer,
                    DropPeer(PeerDropReason),
                }

                let action = {
                    let Some(peer) = self.peers.get_mut(&peer_id) else {
                        break;
                    };
                    if peer
                        .outbox
                        .is_stalled(now_ms, self.limits.send_stall_timeout_ms)
                    {
                        StepAction::DropPeer(PeerDropReason::SendStalled)
                    } else if peer.outbox.waiting_write_ready {
                        StepAction::StopPeer
                    } else {
                        let mut sar_drop: Option<PeerDropReason> = None;
                        if peer.outbox.in_flight.is_none() {
                            if let Some(next_frame) = peer.outbox.pop_highest_priority() {
                                match peer.outbox.fragmenter.fragment(&next_frame.bytes, peer.mtu) {
                                    Ok(fragments) => {
                                        peer.outbox.in_flight = Some(InFlightFrame {
                                            priority: next_frame.priority,
                                            frame_bytes: next_frame.bytes.len(),
                                            enqueued_at_ms: next_frame.enqueued_at_ms,
                                            fragments,
                                            next_index: 0,
                                        });
                                    }
                                    Err(err) => {
                                        sar_drop = Some(PeerDropReason::SarError(err));
                                    }
                                }
                            }
                        }

                        if let Some(reason) = sar_drop {
                            StepAction::DropPeer(reason)
                        } else if let Some(in_flight) = peer.outbox.in_flight.as_ref() {
                            let chunk = &in_flight.fragments[in_flight.next_index];
                            if chunk.len() > peer.mtu {
                                StepAction::DropPeer(PeerDropReason::MtuExceededInFlight {
                                    chunk_len: chunk.len(),
                                    current_mtu: peer.mtu,
                                })
                            } else {
                                StepAction::SendChunk(chunk.clone())
                            }
                        } else {
                            StepAction::StopPeer
                        }
                    }
                };

                match action {
                    StepAction::StopPeer => break,
                    StepAction::DropPeer(reason) => {
                        self.drop_peer_internal(peer_id, reason, Some(backend));
                        break;
                    }
                    StepAction::SendChunk(chunk) => {
                        let chunk_len = chunk.len();
                        match backend.write_fragment(peer_id, &chunk) {
                            BleWriteResult::Accepted => {
                                total_sent += 1;
                                sent_for_peer += 1;
                                if let Some(peer) = self.peers.get_mut(&peer_id) {
                                    let stats = self.stats.entry(peer_id).or_default();
                                    stats.fragments_tx += 1;
                                    stats.bytes_tx += chunk_len as u64;
                                    if let Some(in_flight) = peer.outbox.in_flight.as_mut() {
                                        in_flight.next_index += 1;
                                        if in_flight.next_index >= in_flight.fragments.len() {
                                            match in_flight.priority {
                                                FramePriority::Emergency => {
                                                    stats.frames_transmitted_emergency += 1
                                                }
                                                FramePriority::Critical => {
                                                    stats.frames_transmitted_critical += 1
                                                }
                                                FramePriority::Bulk => {
                                                    stats.frames_transmitted_bulk += 1
                                                }
                                            }
                                            peer.outbox.in_flight = None;
                                        }
                                    }
                                }
                            }
                            BleWriteResult::Backpressured => {
                                if let Some(peer) = self.peers.get_mut(&peer_id) {
                                    peer.outbox.waiting_write_ready = true;
                                }
                                let stats = self.stats.entry(peer_id).or_default();
                                stats.backpressure_events += 1;
                                self.events.push(RelayEvent::BackpressureObserved { peer_id });
                                break;
                            }
                            BleWriteResult::Unavailable => {
                                self.drop_peer_internal(
                                    peer_id,
                                    PeerDropReason::WriteUnavailable,
                                    Some(backend),
                                );
                                break;
                            }
                        }
                    }
                }
            }
        }

        total_sent
    }

    /// Periodic maintenance: enforce half-frame reassembly timeouts and slow-peer send stall timeouts.
    pub fn step(&mut self, backend: Option<&dyn BlePlatformBackend>, now_ms: u64) {
        let peer_ids: Vec<u64> = self.peers.keys().copied().collect();
        for peer_id in peer_ids {
            let reason = {
                let Some(peer) = self.peers.get_mut(&peer_id) else {
                    continue;
                };
                if let Some(sar_err) = peer.reassembler.check_timeout(now_ms) {
                    Some(PeerDropReason::SarError(sar_err))
                } else if peer
                    .outbox
                    .is_stalled(now_ms, self.limits.send_stall_timeout_ms)
                {
                    Some(PeerDropReason::SendStalled)
                } else {
                    None
                }
            };
            if let Some(r) = reason {
                self.drop_peer_internal(peer_id, r, backend);
            }
        }
    }

    /// Feed an inbound BT-SAR fragment from `peer_id`.
    /// Any BT-SAR error, MSRM v2 decode error, or same-key payload conflict fails closed immediately.
    pub fn on_fragment(
        &mut self,
        peer_id: u64,
        fragment: &[u8],
        now_ms: u64,
        backend: Option<&dyn BlePlatformBackend>,
    ) -> Option<MsrmV2Frame> {
        let step_result = {
            let Some(peer) = self.peers.get_mut(&peer_id) else {
                return None;
            };
            let stats = self.stats.entry(peer_id).or_default();
            stats.fragments_rx += 1;
            stats.bytes_rx += fragment.len() as u64;
            peer.reassembler.receive(fragment, now_ms)
        };

        let raw_frame = match step_result {
            Ok(BtSarStep::Incomplete) => return None,
            Ok(BtSarStep::Frame(frame)) => frame,
            Err(sar_err) => {
                self.drop_peer_internal(peer_id, PeerDropReason::SarError(sar_err), backend);
                return None;
            }
        };

        match decode_msrm_v2(&raw_frame) {
            Err(decode_err) => {
                self.drop_peer_internal(
                    peer_id,
                    PeerDropReason::DecodeError(decode_err.to_string()),
                    backend,
                );
                None
            }
            Ok(MsrmV2Frame::Emergency(incident)) => {
                let fresh = self.seen_incidents.record(incident);
                let stats = self.stats.entry(peer_id).or_default();
                stats.frames_received_emergency += 1;
                self.events.push(RelayEvent::EmergencyReceived {
                    peer_id,
                    incident,
                    duplicate: !fresh,
                });
                Some(MsrmV2Frame::Emergency(incident))
            }
            Ok(MsrmV2Frame::Ordinary(message)) => {
                match self.seen_ordinary.record(message.key, &raw_frame) {
                    OrdinaryDedupOutcome::Conflict => {
                        let key = message.key;
                        self.events.push(RelayEvent::ProtocolConflict { peer_id, key });
                        self.drop_peer_internal(peer_id, PeerDropReason::ProtocolConflict, backend);
                        None
                    }
                    OrdinaryDedupOutcome::Fresh => {
                        let stats = self.stats.entry(peer_id).or_default();
                        stats.frames_received_ordinary += 1;
                        self.events.push(RelayEvent::OrdinaryFrameReceived {
                            peer_id,
                            message: message.clone(),
                            duplicate: false,
                        });
                        Some(MsrmV2Frame::Ordinary(message))
                    }
                    OrdinaryDedupOutcome::Duplicate => {
                        let stats = self.stats.entry(peer_id).or_default();
                        stats.frames_received_ordinary += 1;
                        self.events.push(RelayEvent::OrdinaryFrameReceived {
                            peer_id,
                            message: message.clone(),
                            duplicate: true,
                        });
                        Some(MsrmV2Frame::Ordinary(message))
                    }
                }
            }
        }
    }

    fn drop_peer_internal(
        &mut self,
        peer_id: u64,
        reason: PeerDropReason,
        backend: Option<&dyn BlePlatformBackend>,
    ) {
        let Some(mut peer) = self.peers.remove(&peer_id) else {
            return;
        };
        let generation = peer.generation;
        peer.outbox.clear();
        drop(peer);

        let stats = self.stats.entry(peer_id).or_default();
        match &reason {
            PeerDropReason::PeerDisconnected => stats.disconnects += 1,
            PeerDropReason::SendStalled => stats.stall_drops += 1,
            _ => stats.fault_drops += 1,
        }
        self.events.push(RelayEvent::PeerDropped {
            peer_id,
            generation,
            reason,
        });
        if let Some(b) = backend {
            b.close_link(peer_id);
        }
    }
}

// ============================================================================
// Deterministic Fault Injector & Loopback BlePlatformBackend
// ============================================================================

/// Pure-Rust SplitMix64 deterministic PRNG (zero external crates, cross-platform identical).
#[derive(Debug, Clone)]
pub struct SplitMix64 {
    state: u64,
}

impl SplitMix64 {
    pub fn new(seed: u64) -> Self {
        Self { state: seed }
    }

    pub fn next_u64(&mut self) -> u64 {
        self.state = self.state.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.state;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    pub fn next_range(&mut self, bound: u64) -> u64 {
        if bound == 0 {
            0
        } else {
            self.next_u64() % bound
        }
    }
}

/// Deterministic fault rules injectable into `FaultLoopbackBackend`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FaultRule {
    /// Drop the N-th (1-based) fragment written to `peer_id`.
    DropNthFragment { peer_id: u64, nth: u64 },
    /// Swap fragment `first_nth` and `first_nth + 1` (1-based) written to `peer_id`.
    ReorderPairAt { peer_id: u64, first_nth: u64 },
    /// Emit fragment `nth` (1-based) twice to `peer_id`.
    DuplicateNthFragment { peer_id: u64, nth: u64 },
    /// Drop fragments pseudo-randomly at `per_mille` (0..=1000) rate using the seeded PRNG.
    SeededDropRate { peer_id: u64, per_mille: u16 },
}

#[derive(Debug, Clone)]
pub struct WireChunkRecord {
    pub peer_id: u64,
    pub bytes: Vec<u8>,
}

struct LoopbackInner {
    adapter_state: BleAdapterState,
    peer_mtus: BTreeMap<u64, usize>,
    backpressured_peers: HashSet<u64>,
    unavailable_peers: HashSet<u64>,
    closed_peers: Vec<u64>,
    tx_counts: HashMap<u64, u64>,
    held_for_reorder: HashMap<u64, Vec<u8>>,
    rules: Vec<FaultRule>,
    rng: SplitMix64,
    delivered: VecDeque<WireChunkRecord>,
    wire_trace: Vec<WireChunkRecord>,
    injected_drops: u64,
    injected_reorders: u64,
    injected_duplicates: u64,
}

/// Deterministic in-memory `BlePlatformBackend` supporting per-peer MTU control,
/// per-peer backpressure, and fault injection (drop / reorder / duplicate).
pub struct FaultLoopbackBackend {
    inner: Mutex<LoopbackInner>,
}

impl FaultLoopbackBackend {
    pub fn new(seed: u64) -> Self {
        Self {
            inner: Mutex::new(LoopbackInner {
                adapter_state: BleAdapterState::PoweredOn,
                peer_mtus: BTreeMap::new(),
                backpressured_peers: HashSet::new(),
                unavailable_peers: HashSet::new(),
                closed_peers: Vec::new(),
                tx_counts: HashMap::new(),
                held_for_reorder: HashMap::new(),
                rules: Vec::new(),
                rng: SplitMix64::new(seed),
                delivered: VecDeque::new(),
                wire_trace: Vec::new(),
                injected_drops: 0,
                injected_reorders: 0,
                injected_duplicates: 0,
            }),
        }
    }

    pub fn set_peer_mtu(&self, peer_id: u64, mtu_payload: usize) {
        let clamped = clamp_payload_limit(mtu_payload) as usize;
        self.inner.lock().unwrap().peer_mtus.insert(peer_id, clamped);
    }

    pub fn set_peer_backpressured(&self, peer_id: u64, backpressured: bool) {
        let mut inner = self.inner.lock().unwrap();
        if backpressured {
            inner.backpressured_peers.insert(peer_id);
        } else {
            inner.backpressured_peers.remove(&peer_id);
        }
    }

    pub fn set_peer_unavailable(&self, peer_id: u64, unavailable: bool) {
        let mut inner = self.inner.lock().unwrap();
        if unavailable {
            inner.unavailable_peers.insert(peer_id);
        } else {
            inner.unavailable_peers.remove(&peer_id);
        }
    }

    pub fn add_fault_rule(&self, rule: FaultRule) {
        self.inner.lock().unwrap().rules.push(rule);
    }

    pub fn clear_fault_rules(&self) {
        let mut inner = self.inner.lock().unwrap();
        inner.rules.clear();
        inner.held_for_reorder.clear();
    }

    pub fn pop_delivered(&self) -> Option<WireChunkRecord> {
        self.inner.lock().unwrap().delivered.pop_front()
    }

    pub fn drain_delivered(&self) -> Vec<WireChunkRecord> {
        self.inner.lock().unwrap().delivered.drain(..).collect()
    }

    pub fn wire_trace(&self) -> Vec<WireChunkRecord> {
        self.inner.lock().unwrap().wire_trace.clone()
    }

    pub fn closed_peers(&self) -> Vec<u64> {
        self.inner.lock().unwrap().closed_peers.clone()
    }

    pub fn fault_counters(&self) -> (u64, u64, u64) {
        let inner = self.inner.lock().unwrap();
        (
            inner.injected_drops,
            inner.injected_reorders,
            inner.injected_duplicates,
        )
    }
}

impl BlePlatformBackend for FaultLoopbackBackend {
    fn adapter_state(&self) -> BleAdapterState {
        self.inner.lock().unwrap().adapter_state
    }

    fn can_actively_disconnect_peer(&self) -> bool {
        true
    }

    fn start_advertising(&self, _service_uuid: &str, _meta_bytes: &[u8]) -> bool {
        true
    }

    fn stop_advertising(&self) {}

    fn start_scanning(&self, _service_uuid: &str) -> bool {
        true
    }

    fn stop_scanning(&self) {}

    fn open_link(&self, peer_id: u64) -> bool {
        let mut inner = self.inner.lock().unwrap();
        inner.unavailable_peers.remove(&peer_id);
        true
    }

    fn close_link(&self, peer_id: u64) {
        let mut inner = self.inner.lock().unwrap();
        inner.closed_peers.push(peer_id);
        inner.held_for_reorder.remove(&peer_id);
    }

    fn write_fragment(&self, peer_id: u64, fragment: &[u8]) -> BleWriteResult {
        let mut inner = self.inner.lock().unwrap();
        if inner.unavailable_peers.contains(&peer_id) {
            return BleWriteResult::Unavailable;
        }
        if inner.backpressured_peers.contains(&peer_id) {
            return BleWriteResult::Backpressured;
        }

        let nth = {
            let count = inner.tx_counts.entry(peer_id).or_insert(0);
            *count += 1;
            *count
        };
        inner.wire_trace.push(WireChunkRecord {
            peer_id,
            bytes: fragment.to_vec(),
        });

        // Evaluate deterministic fault rules.
        let mut should_drop = false;
        let mut should_duplicate = false;
        let mut hold_for_reorder = false;

        let rules_snapshot = inner.rules.clone();
        for rule in rules_snapshot {
            match rule {
                FaultRule::DropNthFragment {
                    peer_id: target,
                    nth: target_nth,
                } if target == peer_id && target_nth == nth => {
                    should_drop = true;
                }
                FaultRule::ReorderPairAt {
                    peer_id: target,
                    first_nth,
                } if target == peer_id && first_nth == nth => {
                    hold_for_reorder = true;
                }
                FaultRule::DuplicateNthFragment {
                    peer_id: target,
                    nth: target_nth,
                } if target == peer_id && target_nth == nth => {
                    should_duplicate = true;
                }
                FaultRule::SeededDropRate {
                    peer_id: target,
                    per_mille,
                } if target == peer_id && per_mille > 0 => {
                    if inner.rng.next_range(1000) < u64::from(per_mille) {
                        should_drop = true;
                    }
                }
                _ => {}
            }
        }

        if should_drop {
            inner.injected_drops += 1;
            return BleWriteResult::Accepted;
        }

        if hold_for_reorder {
            inner.held_for_reorder.insert(peer_id, fragment.to_vec());
            inner.injected_reorders += 1;
            return BleWriteResult::Accepted;
        }

        inner.delivered.push_back(WireChunkRecord {
            peer_id,
            bytes: fragment.to_vec(),
        });
        if should_duplicate {
            inner.injected_duplicates += 1;
            inner.delivered.push_back(WireChunkRecord {
                peer_id,
                bytes: fragment.to_vec(),
            });
        }
        if let Some(held) = inner.held_for_reorder.remove(&peer_id) {
            inner.delivered.push_back(WireChunkRecord {
                peer_id,
                bytes: held,
            });
        }

        BleWriteResult::Accepted
    }

    fn negotiated_mtu_payload(&self, peer_id: u64) -> i32 {
        let inner = self.inner.lock().unwrap();
        inner
            .peer_mtus
            .get(&peer_id)
            .copied()
            .unwrap_or(BT_SAR_BOUNDED_BLE_MTU) as i32
    }

    fn shutdown(&self) {}
}

// ============================================================================
// Structured Self-Test Runner (reusable by tests, CLI, and two-host --mock)
// ============================================================================

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RelayScenarioOutcome {
    pub name: String,
    pub passed: bool,
    pub detail: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RelaySelfTestReport {
    pub seed: u64,
    pub bounded_mtu: usize,
    pub minimum_mtu: usize,
    pub prototype_only: bool,
    pub hardware_verified: bool,
    pub physical_windows_ble_552_verified: bool,
    pub real_robot_safety_verified: bool,
    pub scenarios: Vec<RelayScenarioOutcome>,
}

impl RelaySelfTestReport {
    pub fn all_passed(&self) -> bool {
        !self.scenarios.is_empty() && self.scenarios.iter().all(|s| s.passed)
    }
}

pub fn make_bulk_diagnostic_frame(
    room_id: u64,
    sender_id: u32,
    message_id: u64,
    payload_len: usize,
    fill_byte: u8,
) -> MsrmV2Frame {
    MsrmV2Frame::Ordinary(MsrmV2Message {
        direction: MsrmV2Direction::HostToMember,
        key: MsrmV2MessageKey {
            room_id,
            sender_id,
            membership_id: MsrmV2MembershipId::from_test_index(u64::from(sender_id)),
            attachment_id: 1,
            message_id,
        },
        kind: MsrmV2MessageKind::Diagnostic,
        revision: 0,
        state_fingerprint: 0,
        body: MsrmV2Body::Data(vec![fill_byte; payload_len]),
    })
}

pub fn make_heartbeat_frame(
    room_id: u64,
    sender_id: u32,
    message_id: u64,
    seq: u64,
) -> MsrmV2Frame {
    MsrmV2Frame::Ordinary(MsrmV2Message {
        direction: MsrmV2Direction::HostToMember,
        key: MsrmV2MessageKey {
            room_id,
            sender_id,
            membership_id: MsrmV2MembershipId::from_test_index(u64::from(sender_id)),
            attachment_id: 1,
            message_id,
        },
        kind: MsrmV2MessageKind::Heartbeat,
        revision: 1,
        state_fingerprint: 0xABCD_1234,
        body: MsrmV2Body::Heartbeat(MsrmV2Heartbeat {
            attachment_id: 1,
            sequence: seq,
            echo_attachment_id: None,
            echo_sequence: None,
            revision: 1,
            state_fingerprint: 0xABCD_1234,
        }),
    })
}

pub fn make_emergency_frame(
    room_id: u64,
    origin_member_id: u32,
    incident_sequence: u64,
) -> MsrmV2Frame {
    MsrmV2Frame::Emergency(MsrmV2Incident {
        room_id,
        origin_member_id,
        origin_membership_id: MsrmV2MembershipId::from_test_index(u64::from(origin_member_id)),
        incident_sequence,
    })
}

/// Execute the full deterministic MSRM v2 BLE relay verification battery offline (zero hardware).
pub fn run_msrm_v2_relay_self_test(seed: u64, bounded_mtu: usize) -> RelaySelfTestReport {
    let clamped_mtu = clamp_payload_limit(bounded_mtu) as usize;
    let mut scenarios = Vec::new();

    scenarios.push(scenario_emergency_preemption(
        "emergency_preempts_bulk_bounded_mtu",
        seed,
        clamped_mtu,
    ));
    scenarios.push(scenario_emergency_preemption(
        "emergency_preempts_bulk_20b_fallback",
        seed.wrapping_add(1),
        BT_SAR_MIN_PAYLOAD_MTU,
    ));
    scenarios.push(scenario_slow_peer_isolation(seed.wrapping_add(2), clamped_mtu));
    scenarios.push(scenario_mid_session_mtu_shrink(
        seed.wrapping_add(3),
        clamped_mtu,
    ));
    scenarios.push(scenario_fault_injection_matrix(
        seed.wrapping_add(4),
        BT_SAR_MIN_PAYLOAD_MTU,
    ));
    scenarios.push(scenario_disconnect_mid_reassembly_reconnect(
        seed.wrapping_add(5),
        clamped_mtu,
    ));
    scenarios.push(scenario_bounded_memory_and_dedup(
        seed.wrapping_add(6),
        BT_SAR_MIN_PAYLOAD_MTU,
    ));

    RelaySelfTestReport {
        seed,
        bounded_mtu: clamped_mtu,
        minimum_mtu: BT_SAR_MIN_PAYLOAD_MTU,
        prototype_only: true,
        hardware_verified: false,
        physical_windows_ble_552_verified: false,
        real_robot_safety_verified: false,
        scenarios,
    }
}

fn scenario_emergency_preemption(name: &str, seed: u64, mtu: usize) -> RelayScenarioOutcome {
    const ROOM_ID: u64 = 0x5001;
    let mut tx_relay = MsrmV2Relay::new(RelayLimits::default()).unwrap();
    let mut rx_relay = MsrmV2Relay::new(RelayLimits::default()).unwrap();
    let backend = FaultLoopbackBackend::new(seed);
    backend.set_peer_mtu(1, mtu);
    tx_relay.on_peer_connected(1, mtu).unwrap();
    rx_relay.on_peer_connected(1, mtu).unwrap();

    // Enqueue 8 bulk 600B diagnostic frames and 2 critical heartbeats, then 1 emergency incident.
    for i in 1..=8u64 {
        let bulk = make_bulk_diagnostic_frame(ROOM_ID, 1, i, 600, i as u8);
        assert_eq!(
            tx_relay.enqueue_for_peer(1, &bulk, 100).unwrap(),
            EnqueueOutcome::Enqueued
        );
    }
    for i in 9..=10u64 {
        let hb = make_heartbeat_frame(ROOM_ID, 1, i, i);
        assert_eq!(
            tx_relay.enqueue_for_peer(1, &hb, 100).unwrap(),
            EnqueueOutcome::Enqueued
        );
    }
    let emergency = make_emergency_frame(ROOM_ID, 2, 1);
    assert_eq!(
        tx_relay.enqueue_for_peer(1, &emergency, 100).unwrap(),
        EnqueueOutcome::Enqueued
    );

    let mut received_order = Vec::new();
    for tick in 0..2000u64 {
        let sent = tx_relay.flush_round(&backend, 100 + tick, 1);
        for rec in backend.drain_delivered() {
            if rec.bytes.len() > mtu {
                return RelayScenarioOutcome {
                    name: name.to_owned(),
                    passed: false,
                    detail: format!("chunk length {} exceeded mtu {}", rec.bytes.len(), mtu),
                };
            }
            if let Some(frame) = rx_relay.on_fragment(rec.peer_id, &rec.bytes, 100 + tick, None) {
                received_order.push(frame.priority());
            }
        }
        if sent == 0 {
            break;
        }
    }

    let ok = received_order.len() == 11
        && received_order[0] == FramePriority::Emergency
        && received_order[1] == FramePriority::Critical
        && received_order[2] == FramePriority::Critical
        && received_order[3..].iter().all(|&p| p == FramePriority::Bulk);

    RelayScenarioOutcome {
        name: name.to_owned(),
        passed: ok,
        detail: format!(
            "mtu={mtu}B delivered={} first={:?} chunks={}",
            received_order.len(),
            received_order.first(),
            backend.wire_trace().len()
        ),
    }
}

fn scenario_slow_peer_isolation(seed: u64, mtu: usize) -> RelayScenarioOutcome {
    const ROOM_ID: u64 = 0x5002;
    let mut tx_relay = MsrmV2Relay::new(RelayLimits::default()).unwrap();
    let mut rx_relay = MsrmV2Relay::new(RelayLimits::default()).unwrap();
    let backend = FaultLoopbackBackend::new(seed);
    for peer in [1u64, 2, 3] {
        backend.set_peer_mtu(peer, mtu);
        tx_relay.on_peer_connected(peer, mtu).unwrap();
        rx_relay.on_peer_connected(peer, mtu).unwrap();
    }
    // Peer 2 stalls permanently on BLE backpressure.
    backend.set_peer_backpressured(2, true);

    let bulk = make_bulk_diagnostic_frame(ROOM_ID, 1, 1, 400, 0x33);
    let emergency = make_emergency_frame(ROOM_ID, 1, 42);
    tx_relay.broadcast(&bulk, 1000).unwrap();
    tx_relay.broadcast(&emergency, 1000).unwrap();

    // Drain enough chunks per healthy peer to complete both Emergency and Bulk even at 20B MTU.
    tx_relay.flush_round(&backend, 1010, 64);
    let mut emergency_peers = Vec::new();
    for rec in backend.drain_delivered() {
        if let Some(MsrmV2Frame::Emergency(_)) = rx_relay.on_fragment(rec.peer_id, &rec.bytes, 1010, None) {
            emergency_peers.push(rec.peer_id);
        }
    }

    // Advance virtual clock past send_stall_timeout_ms (2000ms): Peer 2 is isolated & dropped.
    tx_relay.step(Some(&backend), 3001);
    let p2_dropped = !tx_relay.is_peer_connected(2);
    let p2_queued = tx_relay.peer_queued_bytes(2);
    let p2_stats = tx_relay.peer_stats(2).cloned().unwrap_or_default();
    let ok = emergency_peers == vec![1, 3]
        && p2_dropped
        && p2_queued == 0
        && p2_stats.backpressure_events >= 1
        && p2_stats.stall_drops == 1
        && tx_relay.is_peer_connected(1)
        && tx_relay.is_peer_connected(3);

    RelayScenarioOutcome {
        name: "slow_peer_isolation_and_drop_accounting".to_owned(),
        passed: ok,
        detail: format!(
            "healthy_emergency={emergency_peers:?} p2_dropped={p2_dropped} p2_bp={} p2_stall_drops={}",
            p2_stats.backpressure_events, p2_stats.stall_drops
        ),
    }
}

fn scenario_mid_session_mtu_shrink(seed: u64, start_mtu: usize) -> RelayScenarioOutcome {
    const ROOM_ID: u64 = 0x5003;
    let initial_mtu = start_mtu.max(BT_SAR_BOUNDED_BLE_MTU);
    let mut tx_relay = MsrmV2Relay::new(RelayLimits::default()).unwrap();
    let mut rx_relay = MsrmV2Relay::new(RelayLimits::default()).unwrap();
    let backend = FaultLoopbackBackend::new(seed);
    backend.set_peer_mtu(1, initial_mtu);
    tx_relay.on_peer_connected(1, initial_mtu).unwrap();
    rx_relay.on_peer_connected(1, initial_mtu).unwrap();

    // Frame 1 at initial MTU (e.g., 185B).
    let f1 = make_bulk_diagnostic_frame(ROOM_ID, 1, 1, 450, 0x11);
    tx_relay.enqueue_for_peer(1, &f1, 100).unwrap();
    tx_relay.flush_round(&backend, 100, 64);
    let mut decoded_count = 0usize;
    for rec in backend.drain_delivered() {
        if rx_relay.on_fragment(1, &rec.bytes, 100, None).is_some() {
            decoded_count += 1;
        }
    }

    // Shrink MTU to 20B between frames: next frames must seamlessly re-slice into <= 20B chunks.
    backend.set_peer_mtu(1, BT_SAR_MIN_PAYLOAD_MTU);
    let f2 = make_emergency_frame(ROOM_ID, 2, 7);
    let f3 = make_bulk_diagnostic_frame(ROOM_ID, 1, 2, 300, 0x22);
    tx_relay.enqueue_for_peer(1, &f3, 200).unwrap();
    tx_relay.enqueue_for_peer(1, &f2, 200).unwrap();
    tx_relay.flush_round(&backend, 200, 128);
    let mut post_shrink_max_chunk = 0usize;
    let mut post_shrink_order = Vec::new();
    for rec in backend.drain_delivered() {
        post_shrink_max_chunk = post_shrink_max_chunk.max(rec.bytes.len());
        if let Some(frame) = rx_relay.on_fragment(1, &rec.bytes, 200, None) {
            decoded_count += 1;
            post_shrink_order.push(frame.priority());
        }
    }

    // Now test mid-frame MTU shrink: start a large frame at 185B, emit 1 chunk, then shrink to 20B.
    backend.set_peer_mtu(1, initial_mtu);
    let f4 = make_bulk_diagnostic_frame(ROOM_ID, 1, 3, 700, 0x44);
    tx_relay.enqueue_for_peer(1, &f4, 300).unwrap();
    tx_relay.flush_round(&backend, 300, 1);
    backend.set_peer_mtu(1, BT_SAR_MIN_PAYLOAD_MTU);
    tx_relay.flush_round(&backend, 310, 16);
    let mid_frame_dropped = !tx_relay.is_peer_connected(1)
        && tx_relay.drain_events().iter().any(|ev| {
            matches!(
                ev,
                RelayEvent::PeerDropped {
                    peer_id: 1,
                    reason: PeerDropReason::MtuExceededInFlight { .. },
                    ..
                }
            )
        });

    let ok = decoded_count == 3
        && post_shrink_max_chunk <= BT_SAR_MIN_PAYLOAD_MTU
        && post_shrink_order == vec![FramePriority::Emergency, FramePriority::Bulk]
        && mid_frame_dropped;

    RelayScenarioOutcome {
        name: "mid_session_mtu_shrink_185b_to_20b".to_owned(),
        passed: ok,
        detail: format!(
            "decoded={decoded_count} post_shrink_max_chunk={post_shrink_max_chunk}B mid_frame_fail_closed={mid_frame_dropped}"
        ),
    }
}

fn scenario_fault_injection_matrix(seed: u64, mtu: usize) -> RelayScenarioOutcome {
    const ROOM_ID: u64 = 0x5004;
    let cases = [
        ("drop", FaultRule::DropNthFragment { peer_id: 1, nth: 2 }),
        (
            "reorder",
            FaultRule::ReorderPairAt {
                peer_id: 1,
                first_nth: 2,
            },
        ),
        (
            "duplicate",
            FaultRule::DuplicateNthFragment { peer_id: 1, nth: 2 },
        ),
    ];

    let mut details = Vec::new();
    let mut all_ok = true;
    for (idx, (label, rule)) in cases.into_iter().enumerate() {
        let mut tx_relay = MsrmV2Relay::new(RelayLimits::default()).unwrap();
        let mut rx_relay = MsrmV2Relay::new(RelayLimits::default()).unwrap();
        let backend = FaultLoopbackBackend::new(seed + idx as u64);
        backend.set_peer_mtu(1, mtu);
        backend.add_fault_rule(rule);
        tx_relay.on_peer_connected(1, mtu).unwrap();
        rx_relay.on_peer_connected(1, mtu).unwrap();

        let frame = make_bulk_diagnostic_frame(ROOM_ID, 1, 1, 120, 0x77);
        tx_relay.enqueue_for_peer(1, &frame, 100).unwrap();
        tx_relay.flush_round(&backend, 100, 64);

        let mut delivered_frame = false;
        for rec in backend.drain_delivered() {
            if rx_relay.on_fragment(1, &rec.bytes, 100, None).is_some() {
                delivered_frame = true;
            }
        }
        let dropped_fail_closed = !rx_relay.is_peer_connected(1)
            && rx_relay.peer_reassembly_buffered_bytes(1) == 0
            && !delivered_frame;
        if !dropped_fail_closed {
            all_ok = false;
        }
        details.push(format!("{label}:{dropped_fail_closed}"));
    }

    RelayScenarioOutcome {
        name: "fault_injection_drop_reorder_duplicate".to_owned(),
        passed: all_ok,
        detail: details.join(", "),
    }
}

fn scenario_disconnect_mid_reassembly_reconnect(seed: u64, mtu: usize) -> RelayScenarioOutcome {
    const ROOM_ID: u64 = 0x5005;
    let mut tx_relay = MsrmV2Relay::new(RelayLimits::default()).unwrap();
    let mut rx_relay = MsrmV2Relay::new(RelayLimits::default()).unwrap();
    let backend = FaultLoopbackBackend::new(seed);
    backend.set_peer_mtu(1, mtu);
    tx_relay.on_peer_connected(1, mtu).unwrap();
    let gen1 = rx_relay.on_peer_connected(1, mtu).unwrap();

    // Send only 2 chunks of a large bulk frame to leave rx mid-reassembly.
    let large = make_bulk_diagnostic_frame(ROOM_ID, 1, 1, 800, 0xEE);
    tx_relay.enqueue_for_peer(1, &large, 100).unwrap();
    tx_relay.flush_round(&backend, 100, 2);
    for rec in backend.drain_delivered() {
        assert!(rx_relay.on_fragment(1, &rec.bytes, 100, None).is_none());
    }
    let was_mid = rx_relay.peer_is_mid_reassembly(1) && rx_relay.peer_reassembly_buffered_bytes(1) > 0;

    // Disconnect both sides mid-frame: stale bytes must immediately drop to 0.
    tx_relay.on_peer_disconnected(1);
    rx_relay.on_peer_disconnected(1);
    let purged = rx_relay.peer_reassembly_buffered_bytes(1) == 0
        && tx_relay.peer_queued_bytes(1) == 0;

    // Reconnect cleanly at 20B MTU and deliver a fresh Emergency frame without contamination.
    backend.set_peer_mtu(1, BT_SAR_MIN_PAYLOAD_MTU);
    tx_relay.on_peer_connected(1, BT_SAR_MIN_PAYLOAD_MTU).unwrap();
    let gen2 = rx_relay.on_peer_connected(1, BT_SAR_MIN_PAYLOAD_MTU).unwrap();
    let emergency = make_emergency_frame(ROOM_ID, 3, 9);
    tx_relay.enqueue_for_peer(1, &emergency, 500).unwrap();
    tx_relay.flush_round(&backend, 500, 64);

    let mut received = None;
    for rec in backend.drain_delivered() {
        if let Some(frame) = rx_relay.on_fragment(1, &rec.bytes, 500, None) {
            received = Some(frame);
        }
    }

    let ok = was_mid
        && purged
        && gen2 > gen1
        && received == Some(emergency)
        && rx_relay.peer_reassembly_buffered_bytes(1) == 0;

    RelayScenarioOutcome {
        name: "disconnect_mid_reassembly_and_clean_reconnect".to_owned(),
        passed: ok,
        detail: format!("was_mid={was_mid} purged={purged} gen={gen1}->{gen2}"),
    }
}

fn scenario_bounded_memory_and_dedup(seed: u64, mtu: usize) -> RelayScenarioOutcome {
    const ROOM_ID: u64 = 0x5006;
    let limits = RelayLimits::default();
    let byte_cap = limits.max_total_queued_bytes;
    let mut tx_relay = MsrmV2Relay::new(limits.clone()).unwrap();
    let mut rx_relay = MsrmV2Relay::new(limits).unwrap();
    let backend = FaultLoopbackBackend::new(seed);
    backend.set_peer_mtu(1, mtu);
    tx_relay.on_peer_connected(1, mtu).unwrap();
    rx_relay.on_peer_connected(1, mtu).unwrap();

    // Flood 120 × 900B bulk frames (~108 KiB > 32 KiB cap) without flushing.
    let mut bulk_dropped = 0u64;
    for i in 1..=120u64 {
        let f = make_bulk_diagnostic_frame(ROOM_ID, 1, i, 900, (i & 0xFF) as u8);
        if tx_relay.enqueue_for_peer(1, &f, 100).unwrap()
            == EnqueueOutcome::BulkDroppedBackpressure
        {
            bulk_dropped += 1;
        }
        assert!(tx_relay.peer_queued_bytes(1) <= byte_cap);
    }

    // Even after a full bulk flood, Emergency MUST still be admitted and transmitted first!
    let emergency = make_emergency_frame(ROOM_ID, 4, 1);
    let em_outcome = tx_relay.enqueue_for_peer(1, &emergency, 100).unwrap();
    let bounded = tx_relay.peer_queued_bytes(1) <= byte_cap;

    // Flush only enough chunks for the first frame (Emergency = 4 chunks at 20B MTU).
    tx_relay.flush_round(&backend, 100, 4);
    let mut first_frame = None;
    for rec in backend.drain_delivered() {
        if let Some(frame) = rx_relay.on_fragment(1, &rec.bytes, 100, None) {
            first_frame = Some(frame);
        }
    }

    // Duplicate Emergency frame must be marked duplicate:true and never drop/clear.
    tx_relay.enqueue_for_peer(1, &emergency, 200).unwrap();
    tx_relay.flush_round(&backend, 200, 4);
    for rec in backend.drain_delivered() {
        rx_relay.on_fragment(1, &rec.bytes, 200, None);
    }
    let events = rx_relay.drain_events();
    let fresh_em = events
        .iter()
        .filter(|e| matches!(e, RelayEvent::EmergencyReceived { duplicate: false, .. }))
        .count();
    let dup_em = events
        .iter()
        .filter(|e| matches!(e, RelayEvent::EmergencyReceived { duplicate: true, .. }))
        .count();

    let ok = bulk_dropped > 0
        && em_outcome == EnqueueOutcome::Enqueued
        && bounded
        && first_frame == Some(emergency)
        && fresh_em == 1
        && dup_em == 1;

    RelayScenarioOutcome {
        name: "bounded_memory_under_bulk_flood_and_emergency_dedup".to_owned(),
        passed: ok,
        detail: format!(
            "bulk_dropped={bulk_dropped} peak_bytes={} cap={byte_cap} fresh_em={fresh_em} dup_em={dup_em}",
            tx_relay.peer_stats(1).map_or(0, |s| s.peak_queued_bytes)
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn relay_self_test_battery_passes_deterministically() {
        let r1 = run_msrm_v2_relay_self_test(0x5EED_2026, BT_SAR_BOUNDED_BLE_MTU);
        let r2 = run_msrm_v2_relay_self_test(0x5EED_2026, BT_SAR_BOUNDED_BLE_MTU);
        assert!(r1.all_passed(), "relay self-test failed: {r1:?}");
        assert_eq!(r1, r2, "seeded self-test must be deterministic");
        assert!(r1.prototype_only);
        assert!(!r1.hardware_verified);
        assert!(!r1.physical_windows_ble_552_verified);
        assert!(!r1.real_robot_safety_verified);
    }

    #[test]
    fn emergency_preempts_queued_bulk_even_when_one_bulk_is_already_in_flight() {
        const ROOM_ID: u64 = 0x7001;
        let mut tx = MsrmV2Relay::new(RelayLimits::default()).unwrap();
        let mut rx = MsrmV2Relay::new(RelayLimits::default()).unwrap();
        let backend = FaultLoopbackBackend::new(42);
        backend.set_peer_mtu(1, BT_SAR_MIN_PAYLOAD_MTU);
        tx.on_peer_connected(1, BT_SAR_MIN_PAYLOAD_MTU).unwrap();
        rx.on_peer_connected(1, BT_SAR_MIN_PAYLOAD_MTU).unwrap();

        for i in 1..=5u64 {
            let bulk = make_bulk_diagnostic_frame(ROOM_ID, 1, i, 200, i as u8);
            tx.enqueue_for_peer(1, &bulk, 10).unwrap();
        }
        // Start sending bulk #1 (only 1 chunk out of 17).
        assert_eq!(tx.flush_round(&backend, 10, 1), 1);
        for rec in backend.drain_delivered() {
            assert!(rx.on_fragment(1, &rec.bytes, 10, None).is_none());
        }

        // Now Emergency arrives while bulk #1 is mid-flight and bulk #2..#5 are queued!
        let emergency = make_emergency_frame(ROOM_ID, 2, 1);
        tx.enqueue_for_peer(1, &emergency, 20).unwrap();

        let mut received = Vec::new();
        for tick in 0..500u64 {
            let sent = tx.flush_round(&backend, 20 + tick, 1);
            for rec in backend.drain_delivered() {
                if let Some(frame) = rx.on_fragment(1, &rec.bytes, 20 + tick, None) {
                    received.push(frame);
                }
            }
            if sent == 0 {
                break;
            }
        }
        assert_eq!(received.len(), 6);
        // Bulk #1 finishes cleanly (no BT-SAR poison), then Emergency IMMEDIATELY preempts bulk #2..#5!
        assert_eq!(received[0].priority(), FramePriority::Bulk);
        assert_eq!(received[1], emergency);
        assert!(received[2..].iter().all(|f| f.priority() == FramePriority::Bulk));
    }

    #[test]
    fn ordinary_same_key_payload_conflict_fails_closed() {
        const ROOM_ID: u64 = 0x7002;
        let mut rx = MsrmV2Relay::new(RelayLimits::default()).unwrap();
        rx.on_peer_connected(1, BT_SAR_BOUNDED_BLE_MTU).unwrap();

        let f1 = make_bulk_diagnostic_frame(ROOM_ID, 1, 99, 16, 0xAA);
        let f2 = make_bulk_diagnostic_frame(ROOM_ID, 1, 99, 16, 0xBB);
        let mut frag = BtSarFragmenter::new(0);
        for chunk in frag.fragment(&f1.encode().unwrap(), BT_SAR_BOUNDED_BLE_MTU).unwrap() {
            let out = rx.on_fragment(1, &chunk, 100, None);
            assert_eq!(out, Some(f1.clone()));
        }
        for chunk in frag.fragment(&f2.encode().unwrap(), BT_SAR_BOUNDED_BLE_MTU).unwrap() {
            assert!(rx.on_fragment(1, &chunk, 110, None).is_none());
        }
        assert!(!rx.is_peer_connected(1));
        let events = rx.drain_events();
        assert!(events
            .iter()
            .any(|e| matches!(e, RelayEvent::ProtocolConflict { peer_id: 1, .. })));
        assert!(events.iter().any(|e| matches!(
            e,
            RelayEvent::PeerDropped {
                peer_id: 1,
                reason: PeerDropReason::ProtocolConflict,
                ..
            }
        )));
    }
}
