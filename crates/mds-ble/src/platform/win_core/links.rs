//! Central（方向 B 房主、方向 A 成员）的地址簿、链路表与建链流程（#551）。
//!
//! `open_link` 只登记「开始建链」就返回。解析设备 / 服务 / 特征、写 CCCD 订阅这些会阻塞的
//! 平台步骤全部在链路线程池的工作线程上跑，每一步之间核对这次建链是否还有效（没被取消、
//! 没被停扫换代、射频没关、后端没停）。链路表只有三种相位：
//!
//! - [`Phase::Known`]：只在地址簿里——扫到过，或者链路断了以后留档。不占任何平台句柄，
//!   所以 `stop_scanning`、换扫描目标都没有需要清理的东西。
//! - [`Phase::Opening`]：已受理 `open_link`，平台步骤在线程池里。
//! - [`Phase::Open`]：订阅完成，可以收发；平台句柄由表项持有，摘表时交还给传输层释放。
//!
//! 每次建链一个代次，所有迟到结果按（对端, 代次）对号：对不上就只释放句柄、不发事件。
//! 扫描同理带代次：停扫或重新开扫之后，旧扫描的发现结果一律丢弃。
//!
//! 每一次被受理的 `open_link` 恰好以一条 `PeerConnected` 或一条 `PeerDisconnected` 结束
//! （后端停机除外——停机后不再发任何事件），与 macOS `mds_cb_open_link` 的异步契约一致。

use crate::{BleAdapterState, BlePlatformEvent};
use std::collections::{HashMap, HashSet};
use std::sync::mpsc::Sender;
use std::sync::Arc;
use std::time::{Duration, Instant};

use super::backend::{emit, CoreState, BackendCore, Role, Transport};
#[cfg(test)]
use super::pool::PoolStats;
use super::ServiceId;

/// 建链 / 发现的某一步没走完的原因。
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum OpenFailure {
    /// 两个平台步骤之间发现这次建链已经作废（取消 / 停扫换代 / 射频关闭 / 停机）。
    Cancelled,
    /// 某一步超过了总期限，操作已被取消。
    TimedOut(&'static str),
    /// 某一步以错误结束。
    Failed { step: &'static str, detail: String },
}

impl OpenFailure {
    pub(crate) fn reason(&self) -> String {
        match self {
            Self::Cancelled => "link setup was cancelled before it finished".to_owned(),
            Self::TimedOut(step) => {
                format!("WinRT link setup timed out during {step}; link dropped fail-closed")
            }
            Self::Failed { step, detail } => {
                format!("WinRT link setup failed during {step}: {detail}")
            }
        }
    }
}

/// 建链成功：核心留下的写句柄，加上适配层日后要回收的全部句柄。
pub(crate) struct OpenedLink<L, H> {
    pub(crate) link: L,
    pub(crate) handles: H,
    pub(crate) mtu_payload: i32,
}

/// `open_link` 的当场判定。
pub(crate) enum OpenRequest<T> {
    /// 已经连着：什么都不用做。
    AlreadyOpen,
    /// 已经在建：不重复发起。
    AlreadyOpening,
    /// 受理了：调用方拿代次与目标去线程池上跑平台步骤。
    Start { gen: u64, target: T },
    /// 当场拒绝（未知对端）；不会有任何事件。
    Rejected(&'static str),
}

pub(super) enum Phase<T: Transport> {
    Known,
    Opening { gen: u64 },
    Open {
        gen: u64,
        link: T::Link,
        handles: T::Handles,
        mtu_payload: i32,
    },
}

pub(super) struct PeerEntry<T: Transport> {
    addr: u64,
    service: ServiceId,
    target: T::Target,
    phase: Phase<T>,
}

/// 摘链的结果：撤销的是一次进行中的建链，还是一条已打开的链路。
pub(super) enum Teardown<H> {
    Opening,
    /// 句柄在这里交给调用方，由它放锁之后还给传输层。
    Open { gen: u64, handles: H },
}

/// 收到一条广告之后要不要为这个地址发起读元数据。
pub(crate) enum DiscoveryClaim {
    /// 没在扫描、同一地址已在读、本次扫描已上报过、或上次尝试还在重试间隔里。
    Ignore,
    /// 认领了：调用方去线程池上读元数据，结束后带 `scan_gen` 回来结算。
    Spawn,
}

/// 读元数据的任务结束之后怎么处理。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum DiscoverySettlement {
    /// 扫描已停或已换代：丢弃。
    Stale,
    /// 这个对端已经连着 / 在建，或本次扫描已经上报过：不发事件。
    AlreadyLinked,
    /// 发 `PeerDiscovered`。
    Report,
}

pub(super) struct LinkTable<T: Transport> {
    /// 扫描代次，每开一次扫描加一；`scan_active` 为假时任何发现结果都不算数。
    scan_gen: u64,
    pub(super) scan_active: bool,
    /// 最近一代扫描是被系统异常停掉的（而不是我们主动停的）：只有这时才允许自动重启。
    pub(super) aborted: bool,
    peers: HashMap<u64, PeerEntry<T>>,
    peer_by_addr: HashMap<u64, u64>,
    next_link_gen: u64,
    /// 正在读元数据的地址。
    discovering: HashSet<u64>,
    /// 本次扫描里已经上报过 `PeerDiscovered` 的地址 → 代次。
    reported: HashMap<u64, u64>,
    /// 上次为一个地址发起读元数据的时刻；失败之后按间隔重试，不跟着广告频率空转。
    attempted: HashMap<u64, Instant>,
}

impl<T: Transport> Default for LinkTable<T> {
    fn default() -> Self {
        Self {
            scan_gen: 0,
            scan_active: false,
            aborted: false,
            peers: HashMap::new(),
            peer_by_addr: HashMap::new(),
            next_link_gen: 0,
            discovering: HashSet::new(),
            reported: HashMap::new(),
            attempted: HashMap::new(),
        }
    }
}

impl<T: Transport> LinkTable<T> {
    /// 地址 → 对端编号。同一地址在一个后端的生命周期里编号不变。
    fn peer_id_for(&mut self, addr: u64, next_peer_id: &mut u64) -> u64 {
        if let Some(pid) = self.peer_by_addr.get(&addr) {
            return *pid;
        }
        let new_pid = (*next_peer_id).max(10);
        *next_peer_id = new_pid.saturating_add(1);
        self.peer_by_addr.insert(addr, new_pid);
        new_pid
    }

    fn upsert_known(&mut self, peer_id: u64, addr: u64, service: ServiceId, target: T::Target) {
        match self.peers.get_mut(&peer_id) {
            // 已连上 / 在建的链路原样保留，只更新地址簿里那一份。
            Some(entry) => {
                if matches!(entry.phase, Phase::Known) {
                    entry.target = target;
                    entry.service = service;
                }
            }
            None => {
                self.peers.insert(
                    peer_id,
                    PeerEntry {
                        addr,
                        service,
                        target,
                        phase: Phase::Known,
                    },
                );
            }
        }
    }

    /// 登记一个地址簿条目（测试摆布用；生产路径是 [`Self::claim_discovery`]）。
    #[cfg(test)]
    pub(super) fn admit(
        &mut self,
        addr: u64,
        service: ServiceId,
        target: T::Target,
        next_peer_id: &mut u64,
    ) -> u64 {
        let peer_id = self.peer_id_for(addr, next_peer_id);
        self.upsert_known(peer_id, addr, service, target);
        peer_id
    }

    fn peer_of_addr(&self, addr: u64) -> Option<u64> {
        self.peer_by_addr.get(&addr).copied()
    }

    pub(super) fn begin(&mut self, peer_id: u64) -> OpenRequest<T::Target> {
        match self.peers.get(&peer_id).map(|e| &e.phase) {
            None => OpenRequest::Rejected("unknown peer (not discovered in this session)"),
            Some(Phase::Open { .. }) => OpenRequest::AlreadyOpen,
            Some(Phase::Opening { .. }) => OpenRequest::AlreadyOpening,
            Some(Phase::Known) => {
                let gen = self.next_link_gen.max(1);
                self.next_link_gen = gen.saturating_add(1);
                let entry = self.peers.get_mut(&peer_id).expect("checked above");
                let target = entry.target.clone();
                entry.phase = Phase::Opening { gen };
                OpenRequest::Start { gen, target }
            }
        }
    }

    pub(super) fn still_wanted(&self, peer_id: u64, gen: u64) -> bool {
        matches!(
            self.peers.get(&peer_id).map(|e| &e.phase),
            Some(Phase::Opening { gen: current }) if *current == gen
        )
    }

    /// 建链成功：相位换成 `Open`。已经作废（或后端已停机）就把句柄原样还回去。
    pub(super) fn install(
        &mut self,
        peer_id: u64,
        gen: u64,
        link: T::Link,
        handles: T::Handles,
        mtu_payload: i32,
    ) -> Result<(), T::Handles> {
        if !self.still_wanted(peer_id, gen) {
            return Err(handles);
        }
        let entry = self.peers.get_mut(&peer_id).expect("still_wanted implies present");
        entry.phase = Phase::Open {
            gen,
            link,
            handles,
            mtu_payload,
        };
        Ok(())
    }

    /// 建链失败：`Opening{gen}` 回到 `Known`。返回这次失败是不是「现役」的（要不要上报）。
    pub(super) fn fail(&mut self, peer_id: u64, gen: u64) -> bool {
        if !self.still_wanted(peer_id, gen) {
            return false;
        }
        self.to_known(peer_id);
        true
    }

    fn to_known(&mut self, peer_id: u64) {
        if let Some(entry) = self.peers.get_mut(&peer_id) {
            entry.phase = Phase::Known;
            // 链路没了以后对端再广播时要能被重新发现。
            self.reported.remove(&entry.addr);
        }
    }

    pub(super) fn is_open(&self, peer_id: u64, gen: u64) -> bool {
        matches!(
            self.peers.get(&peer_id).map(|e| &e.phase),
            Some(Phase::Open { gen: current, .. }) if *current == gen
        )
    }

    pub(super) fn write_handle(&self, peer_id: u64) -> Option<T::Link> {
        match self.peers.get(&peer_id).map(|e| &e.phase) {
            Some(Phase::Open { link, .. }) => Some(link.clone()),
            _ => None,
        }
    }

    /// 已打开链路的代次（没打开时为 `None`）。
    #[cfg(test)]
    pub(super) fn open_gen(&self, peer_id: u64) -> Option<u64> {
        match self.peers.get(&peer_id).map(|e| &e.phase) {
            Some(Phase::Open { gen, .. }) => Some(*gen),
            _ => None,
        }
    }

    pub(super) fn open_mtu(&self, peer_id: u64) -> Option<i32> {
        match self.peers.get(&peer_id).map(|e| &e.phase) {
            Some(Phase::Open { mtu_payload, .. }) => Some(*mtu_payload),
            _ => None,
        }
    }

    /// 摘掉一条链路或撤销一次建链。`expected_gen` 核对代次（`None` 表示本地发起、不核对）。
    /// 对不上号——已经摘了、已经换代、或者只是地址簿条目——返回 `None`，什么都不做，
    /// 所以重复清理天然幂等。
    pub(super) fn teardown(
        &mut self,
        peer_id: u64,
        expected_gen: Option<u64>,
    ) -> Option<Teardown<T::Handles>> {
        let current = match self.peers.get(&peer_id).map(|e| &e.phase)? {
            Phase::Known => return None,
            Phase::Opening { gen } => *gen,
            Phase::Open { gen, .. } => *gen,
        };
        if expected_gen.is_some_and(|g| g != current) {
            return None;
        }
        let entry = self.peers.get_mut(&peer_id)?;
        let old = std::mem::replace(&mut entry.phase, Phase::Known);
        // 链路没了以后对端再广播时要能被重新发现。
        self.reported.remove(&entry.addr);
        Some(match old {
            Phase::Open { handles, .. } => Teardown::Open {
                gen: current,
                handles,
            },
            _ => Teardown::Opening,
        })
    }

    /// 射频关闭 / 停机：所有进行中的建链与已打开的链路全部退回地址簿。
    /// 返回被撤销的建链（对端）与要释放的句柄（对端, 代次, 句柄）。
    pub(super) fn demote_all(&mut self) -> (Vec<u64>, Vec<(u64, u64, T::Handles)>) {
        let ids: Vec<u64> = self
            .peers
            .iter()
            .filter(|(_, e)| !matches!(e.phase, Phase::Known))
            .map(|(pid, _)| *pid)
            .collect();
        let mut openings = Vec::new();
        let mut handles = Vec::new();
        for pid in ids {
            match self.teardown(pid, None) {
                Some(Teardown::Opening) => openings.push(pid),
                Some(Teardown::Open { gen, handles: h }) => handles.push((pid, gen, h)),
                None => {}
            }
        }
        (openings, handles)
    }

    /// 开始一次新的扫描，返回它的代次。旧扫描的在途发现结果从此一律作废。
    pub(super) fn start_scan(&mut self, service: ServiceId) -> u64 {
        self.scan_gen = self.scan_gen.wrapping_add(1).max(1);
        self.scan_active = true;
        self.aborted = false;
        self.discovering.clear();
        self.reported.clear();
        self.attempted.clear();
        // 换了扫描目标：旧房间的地址簿条目不再需要；在建与已打开的链路原样保留。
        let stale: Vec<u64> = self
            .peers
            .iter()
            .filter(|(_, e)| e.service != service && matches!(e.phase, Phase::Known))
            .map(|(pid, _)| *pid)
            .collect();
        for pid in &stale {
            if let Some(addr) = self.peers.remove(pid).map(|e| e.addr) {
                self.peer_by_addr.remove(&addr);
            }
        }
        self.scan_gen
    }

    /// 我们主动停的：之后不允许自动重启。
    pub(super) fn stop_scan(&mut self) {
        self.scan_active = false;
        self.aborted = false;
    }

    /// 这一代扫描是否还在进行。
    pub(super) fn scan_is_live(&self, scan_gen: u64) -> bool {
        self.scan_active && self.scan_gen == scan_gen
    }

    /// 收到一条广告。`scan_gen` 是收到它的那个 watcher 的代次；不是当前代次就当没看见，
    /// 所以旧 watcher 的迟到回调污染不了新扫描。
    pub(super) fn claim_discovery(
        &mut self,
        scan_gen: u64,
        addr: u64,
        service: ServiceId,
        target: T::Target,
        next_peer_id: &mut u64,
        now: Instant,
        retry_interval: Duration,
    ) -> DiscoveryClaim {
        if !self.scan_active || self.scan_gen != scan_gen || addr == 0 {
            return DiscoveryClaim::Ignore;
        }
        if self.discovering.contains(&addr) || self.reported.get(&addr) == Some(&scan_gen) {
            return DiscoveryClaim::Ignore;
        }
        if self
            .attempted
            .get(&addr)
            .is_some_and(|t| t.elapsed() < retry_interval)
        {
            return DiscoveryClaim::Ignore;
        }
        self.attempted.insert(addr, now);
        self.discovering.insert(addr);
        let peer_id = self.peer_id_for(addr, next_peer_id);
        self.upsert_known(peer_id, addr, service, target);
        DiscoveryClaim::Spawn
    }

    /// 读元数据的任务结束。把认领放掉，并判断结果还算不算数。
    pub(super) fn discovery_finished(&mut self, addr: u64, scan_gen: u64) -> DiscoverySettlement {
        self.discovering.remove(&addr);
        if !self.scan_active || self.scan_gen != scan_gen {
            return DiscoverySettlement::Stale;
        }
        let Some(pid) = self.peer_of_addr(addr) else {
            return DiscoverySettlement::Stale;
        };
        // 已经连上 / 在建的对端不再上报；本次扫描已经上报过的也不重复。
        if !matches!(self.peers.get(&pid).map(|e| &e.phase), Some(Phase::Known))
            || self.reported.get(&addr) == Some(&scan_gen)
        {
            return DiscoverySettlement::AlreadyLinked;
        }
        DiscoverySettlement::Report
    }

    /// 一次发现确实上报了：本次扫描里这个地址不再重报。读失败的地址不登记，
    /// 过了重试间隔再来广告时照常重试。
    pub(super) fn mark_reported(&mut self, addr: u64, scan_gen: u64) {
        self.reported.insert(addr, scan_gen);
    }

    /// 读元数据的任务没排上线程池：把认领放掉（纯拥塞，下一次广告再来）。
    pub(super) fn discovery_abandoned(&mut self, addr: u64) {
        self.discovering.remove(&addr);
    }
}

/// 持锁摘链的结果。`release` 是放锁之后要还给传输层的句柄。
pub(super) struct Torn<H> {
    pub(super) acted: bool,
    pub(super) release: Option<(u64, H)>,
}

/// 持锁摘链：作废链路、关门闩、发事件、收句柄。调用方在放锁之后把句柄交给传输层。
pub(super) fn tear_link_locked<T: Transport>(
    st: &mut CoreState<T>,
    events: &Sender<BlePlatformEvent>,
    peer_id: u64,
    expected_gen: Option<u64>,
    reason: &str,
) -> Torn<T::Handles> {
    let Some(torn) = st.central.teardown(peer_id, expected_gen) else {
        return Torn {
            acted: false,
            release: None,
        };
    };
    st.send.close(peer_id);
    let release = match torn {
        Teardown::Open { gen, handles } => Some((gen, handles)),
        Teardown::Opening => None,
    };
    emit(
        events,
        BlePlatformEvent::PeerDisconnected {
            peer_id,
            reason: reason.to_owned(),
        },
    );
    Torn {
        acted: true,
        release,
    }
}

impl<T: Transport> BackendCore<T> {
    /// Central：发起建链（#551）。立即返回：`true` 表示已受理（或者已经连着 / 已经在建），
    /// 之后必有且只有一条 `PeerConnected` 或 `PeerDisconnected`；`false` 表示当场拒绝
    /// （角色不对 / 未知对端 / 射频不可用 / 后端已停机），不会有任何事件。
    /// 调用线程只短暂拿一下状态锁，绝不等待 WinRT。
    pub(crate) fn open_link(self: &Arc<Self>, peer_id: u64) -> bool {
        if self.role != Role::Central {
            return false;
        }
        let request = {
            let mut st = self.lock();
            if st.shut_down || st.adapter_state != BleAdapterState::PoweredOn {
                return false;
            }
            st.central.begin(peer_id)
        };
        let (gen, target) = match request {
            OpenRequest::AlreadyOpen | OpenRequest::AlreadyOpening => return true,
            OpenRequest::Rejected(reason) => {
                emit(
                    &self.events,
                    BlePlatformEvent::Log(format!(
                        "Windows open_link({peer_id}) rejected: {reason}"
                    )),
                );
                return false;
            }
            OpenRequest::Start { gen, target } => (gen, target),
        };
        let (core, transport) = (Arc::clone(self), Arc::clone(&self.transport));
        let timeout = self.timings.open_timeout;
        let submitted = self.link_pool.submit(Box::new(move || {
            let deadline = Instant::now() + timeout;
            let result = transport.open_link(
                &target,
                peer_id,
                gen,
                deadline,
                &|| core.open_still_wanted(peer_id, gen),
            );
            core.settle_open(peer_id, gen, result);
        }));
        if submitted.is_err() {
            // 线程池连排队都排不下：这次建链肯定没开始，立刻按失败收尾，不让上层干等。
            let mut st = self.lock();
            if !st.shut_down && st.central.fail(peer_id, gen) {
                emit(
                    &self.events,
                    BlePlatformEvent::PeerDisconnected {
                        peer_id,
                        reason: "open_link could not be dispatched; link worker pool is full"
                            .to_owned(),
                    },
                );
            }
        }
        true
    }

    /// 建链任务在两个平台步骤之间问：这次建链还算数吗。
    fn open_still_wanted(&self, peer_id: u64, gen: u64) -> bool {
        let st = self.lock();
        !st.shut_down
            && st.adapter_state == BleAdapterState::PoweredOn
            && st.central.still_wanted(peer_id, gen)
    }

    /// 建链任务的结局落地。作废的结果只释放句柄、不发事件。
    fn settle_open(
        &self,
        peer_id: u64,
        gen: u64,
        result: Result<OpenedLink<T::Link, T::Handles>, OpenFailure>,
    ) {
        let mut release = None;
        {
            let mut st = self.lock();
            if st.shut_down {
                // 停机以后才建好的链路：核心不再认它，句柄原样交回去。
                if let Ok(opened) = result {
                    release = Some((gen, opened.handles));
                }
            } else {
                match result {
                    Ok(opened) => {
                        let (link, handles, mtu_payload) =
                            (opened.link, opened.handles, opened.mtu_payload);
                        match st.central.install(peer_id, gen, link, handles, mtu_payload) {
                            Ok(()) => {
                                // 先开门闩再发事件：上层收到 PeerConnected 可能立刻开写。
                                st.send.open(peer_id);
                                emit(
                                    &self.events,
                                    BlePlatformEvent::PeerConnected {
                                        peer_id,
                                        mtu_payload,
                                    },
                                );
                            }
                            Err(handles) => release = Some((gen, handles)),
                        }
                    }
                    Err(failure) => {
                        if st.central.fail(peer_id, gen) {
                            emit(
                                &self.events,
                                BlePlatformEvent::PeerDisconnected {
                                    peer_id,
                                    reason: failure.reason(),
                                },
                            );
                        }
                    }
                }
            }
        }
        if let Some((gen, handles)) = release {
            self.transport.release_link(peer_id, gen, handles);
        }
    }

    /// Central：一条链路没了。远端断开、本地关闭都从这里走：作废这条链路（在途写的完成
    /// 从此不算数）、发 `PeerDisconnected`、把句柄还给传输层。写失败在 `complete_send` 里
    /// 走同一个持锁函数。
    ///
    /// `expected_gen` 是回调带来的代次，对不上说明是旧连接的迟到通知，什么都不做。
    /// 返回是否真的摘掉了东西。
    pub(crate) fn tear_link(&self, peer_id: u64, expected_gen: Option<u64>, reason: &str) -> bool {
        if self.role != Role::Central {
            return false;
        }
        let torn = {
            let mut st = self.lock();
            if st.shut_down {
                return false;
            }
            tear_link_locked(&mut st, &self.events, peer_id, expected_gen, reason)
        };
        let (acted, release) = (torn.acted, torn.release);
        if let Some((gen, handles)) = release {
            self.transport.release_link(peer_id, gen, handles);
        }
        acted
    }

    /// Central：链路还开着时收到的分片才算数；关掉、换代之后的迟到通知一律丢弃。
    pub(crate) fn deliver_link_inbound(&self, peer_id: u64, link_gen: u64, bytes: Vec<u8>) -> bool {
        let st = self.lock();
        if st.shut_down
            || st.adapter_state != BleAdapterState::PoweredOn
            || bytes.is_empty()
            || !st.central.is_open(peer_id, link_gen)
        {
            return false;
        }
        emit(
            &self.events,
            BlePlatformEvent::FragmentReceived { peer_id, bytes },
        );
        true
    }

    /// Central：已打开链路协商出的可载荷字节数（没打开时为 `None`）。
    pub(crate) fn link_mtu(&self, peer_id: u64) -> Option<i32> {
        self.lock().central.open_mtu(peer_id)
    }

    /// Central：开始一次新的扫描，返回它的代次。在途的旧发现结果从此作废；
    /// 旧扫描目标的地址簿条目被清掉，在建与已打开的链路原样保留。
    pub(crate) fn start_scan(&self, service: ServiceId) -> Option<u64> {
        if self.role != Role::Central {
            return None;
        }
        let mut st = self.lock();
        if st.shut_down || st.adapter_state != BleAdapterState::PoweredOn {
            return None;
        }
        Some(st.central.start_scan(service))
    }

    /// Central：停止扫描。在途的发现任务会自己结束并丢弃结果；地址簿留着，
    /// 所以「停扫之后立刻 open_link 刚发现的那个对端」照样能建链。
    pub(crate) fn stop_scan(&self) {
        if self.role != Role::Central {
            return;
        }
        self.lock().central.stop_scan();
    }

    /// Central：收到一条带目标服务 UUID 的广告。认领了就去链路线程池上读元数据，
    /// 结束时带 `scan_gen` 回来结算；调用线程（WinRT 回调）绝不等待。
    pub(crate) fn discover(
        self: &Arc<Self>,
        scan_gen: u64,
        addr: u64,
        rssi: Option<i16>,
        service: ServiceId,
        target: T::Target,
    ) {
        if self.role != Role::Central {
            return;
        }
        let claim = {
            let mut st = self.lock();
            // 射频不可用时 watcher 的迟到回调一律不认领。
            if st.shut_down || st.adapter_state != BleAdapterState::PoweredOn {
                return;
            }
            // 同一把锁内拆开借用：地址簿与下一个 peer_id 是互不相干的两块状态。
            let st = &mut *st;
            st.central.claim_discovery(
                scan_gen,
                addr,
                service,
                target.clone(),
                &mut st.next_peer_id,
                Instant::now(),
                self.timings.discovery_retry,
            )
        };
        let DiscoveryClaim::Spawn = claim else {
            return;
        };
        let (core, transport) = (Arc::clone(self), Arc::clone(&self.transport));
        let timeout = self.timings.open_timeout;
        let submitted = self.link_pool.submit(Box::new(move || {
            let deadline = Instant::now() + timeout;
            let result = transport.read_meta(&target, deadline);
            core.discovery_finished(addr, scan_gen, rssi, result);
        }));
        if submitted.is_err() {
            // 线程池排满：这一次不读。认领放掉，下一帧广告（受重试间隔约束）再来。
            self.lock().central.discovery_abandoned(addr);
        }
    }

    fn discovery_finished(
        &self,
        addr: u64,
        scan_gen: u64,
        rssi: Option<i16>,
        result: Result<Vec<u8>, OpenFailure>,
    ) {
        let mut st = self.lock();
        if st.shut_down {
            return;
        }
        let settlement = st.central.discovery_finished(addr, scan_gen);
        if settlement == DiscoverySettlement::Stale {
            return;
        }
        let Some(peer_id) = st.central.peer_of_addr(addr) else {
            return;
        };
        match (result, settlement) {
            (Err(failure), _) => emit(
                &self.events,
                BlePlatformEvent::Log(format!(
                    "Windows BLE discovery failed for peer={peer_id} (addr={addr}): {}",
                    failure.reason()
                )),
            ),
            (Ok(meta_bytes), DiscoverySettlement::Report) => {
                st.central.mark_reported(addr, scan_gen);
                emit(
                    &self.events,
                    BlePlatformEvent::PeerDiscovered {
                        peer_id,
                        meta_bytes,
                        rssi,
                    },
                );
            }
            (Ok(_), _) => {}
        }
    }

    /// 把一件可以慢的收尾（释放句柄、清 CCCD）丢到链路线程池上去做，调用线程立刻返回。
    /// 线程池已停机或已满时返回 false，由调用方决定就地做哪一部分。
    #[cfg(target_os = "windows")]
    pub(crate) fn offload(&self, job: Box<dyn FnOnce() + Send>) -> bool {
        self.link_pool.submit(job).is_ok()
    }

    /// 链路线程池的即时读数，测试据此断言上限与回收。
    #[cfg(test)]
    pub(crate) fn link_pool_stats(&self) -> PoolStats {
        self.link_pool.stats()
    }

    /// 测试摆布：不经扫描，直接把一个地址登记进地址簿，返回它的 peer_id。
    #[cfg(test)]
    pub(crate) fn admit_peer(&self, addr: u64, service: ServiceId, target: T::Target) -> u64 {
        let mut st = self.lock();
        // 同一把锁内拆开借用：地址簿与下一个 peer_id 是互不相干的两块状态。
        let st = &mut *st;
        st.central.admit(addr, service, target, &mut st.next_peer_id)
    }

    #[cfg(test)]
    pub(crate) fn peer_id_for_addr(&self, addr: u64) -> Option<u64> {
        self.lock().central.peer_of_addr(addr)
    }

    /// 测试断言用：已打开链路的代次。
    #[cfg(test)]
    pub(crate) fn open_gen(&self, peer_id: u64) -> Option<u64> {
        self.lock().central.open_gen(peer_id)
    }
}
