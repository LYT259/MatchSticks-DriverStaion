//! 可控的 WinRT 替身，只给离线测试用。
//!
//! 它记录每一次平台 I/O 的发起顺序，并允许测试把某一次 I/O「扣住」直到显式放行，或者预先
//! 安排一个结局。被扣住的操作等到截止时刻会像真实传输一样报超时。
//!
//! Central 一侧替身与真实适配层同构：建链分「解析」「订阅」两个平台步骤，每一步之前核对
//! `still_wanted`，订阅一开始就持有句柄，之后任何失败路径都把句柄放回去；读元数据读完
//! 不留任何句柄。链路、句柄在替身里只是编号，账本记得每一份交出去的句柄有没有被要回去。

use super::adv::ServerBuildFailure;
use super::backend::{BackendCore, Role, SubscribedClientInfo, Transport};
use super::links::{OpenFailure, OpenedLink};
use super::send::{SendFailure, SendOutcome};
use super::{ServiceId, Timings};
use crate::{BleAdapterState, BleAdvertisingFailReason, BlePlatformEvent, BleWriteResult};
use std::cell::RefCell;
use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::atomic::{AtomicU32, AtomicUsize, Ordering};
use std::sync::mpsc::{self, Receiver};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

/// Peripheral 已订阅客户端的发送目标（通知特征 + 客户端句柄）。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) struct FakeTarget {
    pub(crate) id: u32,
}

/// Central 一条已打开链路的写句柄。`id` 同时是替身账本里的键。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) struct FakeLink {
    pub(crate) id: u32,
}

/// Central：怎么找到对端。替身只认地址。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) struct FakePeer {
    pub(crate) addr: u64,
}

/// 一条已打开链路在适配层的全部句柄：这里就是（对端, 代次）。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct FakeHandles {
    pub(crate) peer: u64,
    pub(crate) gen: u64,
}

/// 建链的两个平台步骤。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) enum Stage {
    Resolve,
    Subscribe,
}

fn stage_name(stage: Stage) -> &'static str {
    match stage {
        Stage::Resolve => "GATT resolve",
        Stage::Subscribe => "CCCD subscribe",
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum OpenPlan {
    Succeed,
    Fail {
        at: Stage,
        detail: &'static str,
    },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct SendRecord {
    pub(crate) target: u32,
    pub(crate) bytes: Vec<u8>,
}

#[derive(Default)]
struct Held {
    blocked: HashSet<u32>,
    verdicts: HashMap<u32, SendOutcome>,
}

#[derive(Default)]
struct OpenCtl {
    /// 被扣住的建链：对端 → 扣在哪一步。
    held: HashMap<u64, Stage>,
    plans: HashMap<u64, OpenPlan>,
}

#[derive(Default)]
struct MetaCtl {
    held: HashSet<u64>,
    plans: HashMap<u64, Result<(), &'static str>>,
}

/// Peripheral GATT 建树计划。
#[derive(Clone, Debug)]
pub(crate) enum ServerPlan {
    Succeed,
    /// 模拟平台操作在取消/停播边界恰好成功并交出了句柄：即便 `still_wanted` 已变 false 也返回 `Ok`，
    /// 用来验证核心自己的代次核对会把迟到句柄原样要回（不依赖传输层自觉）。
    SucceedIgnoringCancel,
    Fail {
        step: &'static str,
        detail: &'static str,
        adapter_state: Option<BleAdapterState>,
        kind: BleAdvertisingFailReason,
    },
}

/// Peripheral 一套建好的 GATT 服务句柄（替身用编号表示）。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct FakeServerHandles {
    pub(crate) id: u64,
    pub(crate) service: ServiceId,
}

#[derive(Default)]
struct ServerFakeState {
    held: HashSet<ServiceId>,
    plans: HashMap<ServiceId, ServerPlan>,
    attempts: Vec<ServiceId>,
    threads: HashSet<std::thread::ThreadId>,
    live: HashMap<u64, ServiceId>,
    released: Vec<u64>,
    stopped_adv: usize,
    reuse_starts: usize,
    reuse_fail: bool,
}

pub(crate) struct FakeControl {
    started: Mutex<Vec<SendRecord>>,
    completed: Mutex<Vec<u32>>,
    active: Mutex<HashMap<u32, usize>>,
    peak_active: AtomicUsize,
    threads_seen: Mutex<HashSet<std::thread::ThreadId>>,
    held: Mutex<Held>,
    wake: Condvar,
    // Central 建链：每一步的发起记录、交出去且还没被要回去的句柄、要回去的记录。
    opens: Mutex<Vec<(u64, u64, Stage)>>,
    open_threads: Mutex<HashSet<std::thread::ThreadId>>,
    open_ctl: Mutex<OpenCtl>,
    open_wake: Condvar,
    live: Mutex<HashMap<u64, (u64, FakeLink)>>,
    released: Mutex<Vec<(u64, u64)>>,
    last_link: Mutex<HashMap<u64, FakeLink>>,
    next_link: AtomicU32,
    // 读元数据：每个地址读了几次。
    metas: Mutex<Vec<u64>>,
    meta_ctl: Mutex<MetaCtl>,
    meta_wake: Condvar,
    server_ctl: Mutex<ServerFakeState>,
    server_wake: Condvar,
    next_server: AtomicU32,
    /// 替身发现的不一致（例如句柄被带着别的代次还回来）。测试收尾时断言它为空。
    faults: Mutex<Vec<String>>,
}

impl FakeControl {
    fn begin(&self, target: u32, bytes: &[u8]) {
        self.threads_seen
            .lock()
            .unwrap()
            .insert(std::thread::current().id());
        let mut active = self.active.lock().unwrap();
        *active.entry(target).or_default() += 1;
        let total: usize = active.values().sum();
        self.peak_active.fetch_max(total, Ordering::SeqCst);
        self.started.lock().unwrap().push(SendRecord {
            target,
            bytes: bytes.to_vec(),
        });
    }

    fn finish(&self, target: u32) {
        // 先记录完成序号再递减在途数：观察到 active == 0 时 completed 必然已包含本次写。
        self.completed.lock().unwrap().push(target);
        let mut active = self.active.lock().unwrap();
        if let Some(n) = active.get_mut(&target) {
            *n = n.saturating_sub(1);
        }
    }

    /// 扣住一个目标：它的平台写会一直等，直到 `release` 或超时。
    pub(crate) fn hold(&self, target: u32) {
        self.held.lock().unwrap().blocked.insert(target);
    }

    /// 放行被扣住的目标，并指定这次（以及紧接着一次）写的结局。
    pub(crate) fn release(&self, target: u32, outcome: SendOutcome) {
        let mut held = self.held.lock().unwrap();
        held.blocked.remove(&target);
        held.verdicts.insert(target, outcome);
        drop(held);
        self.wake.notify_all();
    }

    /// 不扣住，直接给下一次写安排结局。
    pub(crate) fn plan(&self, target: u32, outcome: SendOutcome) {
        self.held.lock().unwrap().verdicts.insert(target, outcome);
    }

    pub(crate) fn is_held(&self, target: u32) -> bool {
        self.held.lock().unwrap().blocked.contains(&target)
    }

    /// 某个目标上已发起的平台写，按发起顺序。
    pub(crate) fn started_for(&self, target: u32) -> Vec<Vec<u8>> {
        self.started
            .lock()
            .unwrap()
            .iter()
            .filter(|r| r.target == target)
            .map(|r| r.bytes.clone())
            .collect()
    }

    /// 某个目标上已经完成（返回了结局）的平台写次数。
    pub(crate) fn completed_for(&self, target: u32) -> usize {
        self.completed
            .lock()
            .unwrap()
            .iter()
            .filter(|id| **id == target)
            .count()
    }

    /// 所有目标的平台写完成顺序（每次 `finish` 记一次目标编号），用于证明因果先后。
    pub(crate) fn completed_order(&self) -> Vec<u32> {
        self.completed.lock().unwrap().clone()
    }

    pub(crate) fn total_started(&self) -> usize {
        self.started.lock().unwrap().len()
    }

    /// 某个目标上此刻正在执行（还没返回）的平台写数。
    pub(crate) fn active_for(&self, target: u32) -> usize {
        self.active
            .lock()
            .unwrap()
            .get(&target)
            .copied()
            .unwrap_or(0)
    }

    /// 所有目标上此刻正在执行的平台写总数。
    pub(crate) fn total_active(&self) -> usize {
        self.active.lock().unwrap().values().sum()
    }

    /// 历史上同时执行的平台写峰值。
    pub(crate) fn peak_active(&self) -> usize {
        self.peak_active.load(Ordering::SeqCst)
    }

    /// 平台写有没有在这条线程上跑过。
    pub(crate) fn ran_on(&self, thread: std::thread::ThreadId) -> bool {
        self.threads_seen.lock().unwrap().contains(&thread)
    }

    fn wait_for(&self, target: u32, timeout: Duration) -> SendOutcome {
        let deadline = Instant::now() + timeout;
        let mut held = self.held.lock().unwrap();
        loop {
            if let Some(verdict) = held.verdicts.remove(&target) {
                return verdict;
            }
            if !held.blocked.contains(&target) {
                return SendOutcome::Delivered;
            }
            // 真传输等到超时会 Cancel 并报超时；放行恰好撞上截止时刻时以放行为准。
            let now = Instant::now();
            if now >= deadline {
                return SendOutcome::Failed(SendFailure::TimedOut);
            }
            let (guard, _waited) = self
                .wake
                .wait_timeout(held, deadline - now)
                .unwrap_or_else(|e| e.into_inner());
            held = guard;
        }
    }

    // ----- Central 建链 -------------------------------------------------

    fn open_step(&self, peer: u64, gen: u64, stage: Stage) {
        self.open_threads
            .lock()
            .unwrap()
            .insert(std::thread::current().id());
        self.opens.lock().unwrap().push((peer, gen, stage));
    }

    fn planned_failure(&self, peer: u64, stage: Stage) -> Option<&'static str> {
        match self.open_ctl.lock().unwrap().plans.get(&peer) {
            Some(OpenPlan::Fail { at, detail }) if *at == stage => Some(detail),
            _ => None,
        }
    }

    pub(crate) fn open_held_at(&self, peer: u64) -> Option<Stage> {
        self.open_ctl.lock().unwrap().held.get(&peer).copied()
    }

    /// 等被扣住的建链放行；到期返回 true。
    fn wait_open(&self, peer: u64, deadline: Instant) -> bool {
        let mut ctl = self.open_ctl.lock().unwrap();
        while ctl.held.contains_key(&peer) {
            let now = Instant::now();
            if now >= deadline {
                return true;
            }
            let (guard, _waited) = self
                .open_wake
                .wait_timeout(ctl, deadline - now)
                .unwrap_or_else(|e| e.into_inner());
            ctl = guard;
        }
        false
    }

    /// 订阅一开始适配层就持有句柄：登记为「交出去了」。
    fn hand_out(&self, peer: u64, gen: u64) -> FakeLink {
        let link = FakeLink {
            id: self.next_link.fetch_add(1, Ordering::SeqCst),
        };
        self.live.lock().unwrap().insert(peer, (gen, link));
        self.last_link.lock().unwrap().insert(peer, link);
        link
    }

    fn take_back(&self, peer: u64, gen: u64) {
        self.live.lock().unwrap().remove(&peer);
        self.released.lock().unwrap().push((peer, gen));
    }

    /// 扣住某个对端的下一次建链，让它停在指定的平台步骤上。
    pub(crate) fn hold_open(&self, peer: u64, at: Stage) {
        self.open_ctl.lock().unwrap().held.insert(peer, at);
    }

    /// 放行被扣住的建链，并指定之后怎么走（默认成功）。
    pub(crate) fn release_open(&self, peer: u64, plan: OpenPlan) {
        let mut ctl = self.open_ctl.lock().unwrap();
        ctl.held.remove(&peer);
        ctl.plans.insert(peer, plan);
        drop(ctl);
        self.open_wake.notify_all();
    }

    /// 不扣住，直接给下一次建链安排结局。
    pub(crate) fn plan_open(&self, peer: u64, plan: OpenPlan) {
        self.open_ctl.lock().unwrap().plans.insert(peer, plan);
    }

    /// 某个对端上已发起的建链步骤，按发起顺序（对端, 代次, 步骤）。
    pub(crate) fn opens_for(&self, peer: u64) -> Vec<(u64, Stage)> {
        self.opens
            .lock()
            .unwrap()
            .iter()
            .filter(|(p, _, _)| *p == peer)
            .map(|(_, g, s)| (*g, *s))
            .collect()
    }

    pub(crate) fn total_opens_started(&self) -> usize {
        self.opens.lock().unwrap().len()
    }

    /// 某个对端发起过几次建链（按代次数，不是按步数）。
    pub(crate) fn open_attempts(&self, peer: u64) -> usize {
        let gens: HashSet<u64> = self
            .opens
            .lock()
            .unwrap()
            .iter()
            .filter(|(p, _, _)| *p == peer)
            .map(|(_, g, _)| *g)
            .collect();
        gens.len()
    }

    /// 建链的平台步骤有没有在这条线程上跑过。
    pub(crate) fn open_ran_on(&self, thread: std::thread::ThreadId) -> bool {
        self.open_threads.lock().unwrap().contains(&thread)
    }

    /// 适配层此刻还持有的链路句柄（对端, 代次），按对端排序。
    pub(crate) fn live_handles(&self) -> Vec<(u64, u64)> {
        let mut out: Vec<(u64, u64)> = self
            .live
            .lock()
            .unwrap()
            .iter()
            .map(|(p, (g, _))| (*p, *g))
            .collect();
        out.sort_unstable();
        out
    }

    /// 核心还回来的句柄，按归还顺序。
    pub(crate) fn released(&self) -> Vec<(u64, u64)> {
        self.released.lock().unwrap().clone()
    }

    /// 替身最近一次交给某个对端的写句柄。
    pub(crate) fn link_of(&self, peer: u64) -> Option<FakeLink> {
        self.last_link.lock().unwrap().get(&peer).copied()
    }

    /// 替身自己发现的不一致。
    pub(crate) fn faults(&self) -> Vec<String> {
        self.faults.lock().unwrap().clone()
    }

    // ----- 读元数据 ------------------------------------------------------

    /// 扣住某个地址的下一次读元数据。
    pub(crate) fn hold_meta(&self, addr: u64) {
        self.meta_ctl.lock().unwrap().held.insert(addr);
    }

    /// 放行被扣住的读元数据；`Err` 让它以错误结束。
    pub(crate) fn release_meta(&self, addr: u64, verdict: Result<(), &'static str>) {
        let mut ctl = self.meta_ctl.lock().unwrap();
        ctl.held.remove(&addr);
        ctl.plans.insert(addr, verdict);
        drop(ctl);
        self.meta_wake.notify_all();
    }

    /// 不扣住，直接给下一次读元数据安排结局。
    pub(crate) fn plan_meta(&self, addr: u64, verdict: Result<(), &'static str>) {
        self.meta_ctl.lock().unwrap().plans.insert(addr, verdict);
    }

    /// 某个地址被读了几次元数据。
    pub(crate) fn meta_reads(&self, addr: u64) -> usize {
        self.metas.lock().unwrap().iter().filter(|a| **a == addr).count()
    }

    fn wait_meta(&self, addr: u64, deadline: Instant) -> bool {
        let mut ctl = self.meta_ctl.lock().unwrap();
        while ctl.held.contains(&addr) {
            let now = Instant::now();
            if now >= deadline {
                return true;
            }
            let (guard, _waited) = self
                .meta_wake
                .wait_timeout(ctl, deadline - now)
                .unwrap_or_else(|e| e.into_inner());
            ctl = guard;
        }
        false
    }

    // ----- Peripheral GATT 服务建树（#593） --------------------------------

    pub(crate) fn hold_server_build(&self, service: ServiceId) {
        self.server_ctl.lock().unwrap().held.insert(service);
    }

    pub(crate) fn release_server_build(&self, service: ServiceId, plan: ServerPlan) {
        let mut st = self.server_ctl.lock().unwrap();
        st.held.remove(&service);
        st.plans.insert(service, plan);
        drop(st);
        self.server_wake.notify_all();
    }

    pub(crate) fn plan_server(&self, service: ServiceId, plan: ServerPlan) {
        let mut st = self.server_ctl.lock().unwrap();
        st.plans.insert(service, plan);
        drop(st);
        self.server_wake.notify_all();
    }

    pub(crate) fn plan_reuse_start_fail(&self, fail: bool) {
        self.server_ctl.lock().unwrap().reuse_fail = fail;
    }

    pub(crate) fn server_attempts(&self, service: ServiceId) -> usize {
        self.server_ctl
            .lock()
            .unwrap()
            .attempts
            .iter()
            .filter(|s| **s == service)
            .count()
    }

    pub(crate) fn total_server_attempts(&self) -> usize {
        self.server_ctl.lock().unwrap().attempts.len()
    }

    pub(crate) fn server_ran_on(&self, thread: std::thread::ThreadId) -> bool {
        self.server_ctl.lock().unwrap().threads.contains(&thread)
    }

    pub(crate) fn live_server_ids(&self) -> Vec<u64> {
        let mut ids: Vec<u64> = self.server_ctl.lock().unwrap().live.keys().copied().collect();
        ids.sort_unstable();
        ids
    }

    pub(crate) fn released_server_ids(&self) -> Vec<u64> {
        self.server_ctl.lock().unwrap().released.clone()
    }

    pub(crate) fn stopped_adv_count(&self) -> usize {
        self.server_ctl.lock().unwrap().stopped_adv
    }

    pub(crate) fn reuse_start_count(&self) -> usize {
        self.server_ctl.lock().unwrap().reuse_starts
    }

    fn run_server_build(
        &self,
        service: ServiceId,
        deadline: Instant,
        still_wanted: &dyn Fn() -> bool,
    ) -> Result<FakeServerHandles, ServerBuildFailure> {
        {
            let mut st = self.server_ctl.lock().unwrap();
            st.threads.insert(std::thread::current().id());
            st.attempts.push(service);
        }
        // 平台操作一旦发起就要等它完成或超时（工作线程上），完成后再核对核心 still_wanted。
        {
            let mut st = self.server_ctl.lock().unwrap();
            while st.held.contains(&service) {
                let now = Instant::now();
                if now >= deadline {
                    return Err(ServerBuildFailure::TimedOut {
                        kind: BleAdvertisingFailReason::GattSetupFailed,
                        step: "held GATT build",
                    });
                }
                let (guard, _waited) = self
                    .server_wake
                    .wait_timeout(st, deadline - now)
                    .unwrap_or_else(|e| e.into_inner());
                st = guard;
            }
        }
        let plan = self
            .server_ctl
            .lock()
            .unwrap()
            .plans
            .get(&service)
            .cloned()
            .unwrap_or(ServerPlan::Succeed);
        if !still_wanted() && !matches!(plan, ServerPlan::SucceedIgnoringCancel) {
            return Err(ServerBuildFailure::Cancelled);
        }
        match plan {
            ServerPlan::Fail {
                step,
                detail,
                adapter_state,
                kind,
            } => Err(ServerBuildFailure::Failed {
                kind,
                step,
                detail: detail.to_owned(),
                adapter_state,
            }),
            ServerPlan::Succeed | ServerPlan::SucceedIgnoringCancel => {
                let id = self.next_server.fetch_add(1, Ordering::SeqCst) as u64;
                self.server_ctl.lock().unwrap().live.insert(id, service);
                Ok(FakeServerHandles { id, service })
            }
        }
    }
}

pub(crate) struct FakeTransport {
    pub(crate) ctl: Arc<FakeControl>,
}

impl FakeTransport {
    pub(crate) fn new() -> (Self, Arc<FakeControl>) {
        let ctl = Arc::new(FakeControl {
            started: Mutex::new(Vec::new()),
            completed: Mutex::new(Vec::new()),
            active: Mutex::new(HashMap::new()),
            peak_active: AtomicUsize::new(0),
            threads_seen: Mutex::new(HashSet::new()),
            held: Mutex::new(Held::default()),
            wake: Condvar::new(),
            opens: Mutex::new(Vec::new()),
            open_threads: Mutex::new(HashSet::new()),
            open_ctl: Mutex::new(OpenCtl::default()),
            open_wake: Condvar::new(),
            live: Mutex::new(HashMap::new()),
            released: Mutex::new(Vec::new()),
            last_link: Mutex::new(HashMap::new()),
            next_link: AtomicU32::new(100),
            metas: Mutex::new(Vec::new()),
            meta_ctl: Mutex::new(MetaCtl::default()),
            meta_wake: Condvar::new(),
            server_ctl: Mutex::new(ServerFakeState::default()),
            server_wake: Condvar::new(),
            next_server: AtomicU32::new(1),
            faults: Mutex::new(Vec::new()),
        });
        (Self { ctl: Arc::clone(&ctl) }, ctl)
    }
}

impl Transport for FakeTransport {
    type NotifyTarget = FakeTarget;
    type Link = FakeLink;
    type Target = FakePeer;
    type Handles = FakeHandles;
    type ServerHandles = FakeServerHandles;

    fn notify(
        &self,
        target: &FakeTarget,
        bytes: &[u8],
        timeout: Duration,
    ) -> SendOutcome {
        self.ctl.begin(target.id, bytes);
        let outcome = self.ctl.wait_for(target.id, timeout);
        self.ctl.finish(target.id);
        outcome
    }

    fn write(&self, link: &FakeLink, bytes: &[u8], timeout: Duration) -> SendOutcome {
        self.ctl.begin(link.id, bytes);
        let outcome = self.ctl.wait_for(link.id, timeout);
        self.ctl.finish(link.id);
        outcome
    }

    fn open_link(
        &self,
        target: &FakePeer,
        peer_id: u64,
        link_gen: u64,
        deadline: Instant,
        still_wanted: &dyn Fn() -> bool,
    ) -> Result<OpenedLink<FakeLink, FakeHandles>, OpenFailure> {
        let _ = target;
        // 与真实适配层同构：每个平台步骤之前核对；步骤一旦开始就只能等到放行或到期。
        if !still_wanted() {
            return Err(OpenFailure::Cancelled);
        }
        self.ctl.open_step(peer_id, link_gen, Stage::Resolve);
        if let Some(detail) = self.ctl.planned_failure(peer_id, Stage::Resolve) {
            return Err(OpenFailure::Failed {
                step: stage_name(Stage::Resolve),
                detail: detail.to_owned(),
            });
        }
        if self.ctl.open_held_at(peer_id) == Some(Stage::Resolve)
            && self.ctl.wait_open(peer_id, deadline)
        {
            return Err(OpenFailure::TimedOut(stage_name(Stage::Resolve)));
        }
        if !still_wanted() {
            return Err(OpenFailure::Cancelled);
        }
        self.ctl.open_step(peer_id, link_gen, Stage::Subscribe);
        // 订阅一开始适配层就持有设备 / 会话 / 回调：之后任何失败路径都要把它们放回去。
        let link = self.ctl.hand_out(peer_id, link_gen);
        if let Some(detail) = self.ctl.planned_failure(peer_id, Stage::Subscribe) {
            self.ctl.take_back(peer_id, link_gen);
            return Err(OpenFailure::Failed {
                step: stage_name(Stage::Subscribe),
                detail: detail.to_owned(),
            });
        }
        if self.ctl.open_held_at(peer_id) == Some(Stage::Subscribe)
            && self.ctl.wait_open(peer_id, deadline)
        {
            self.ctl.take_back(peer_id, link_gen);
            return Err(OpenFailure::TimedOut(stage_name(Stage::Subscribe)));
        }
        Ok(OpenedLink {
            link,
            handles: FakeHandles {
                peer: peer_id,
                gen: link_gen,
            },
            mtu_payload: 244,
        })
    }

    fn read_meta(&self, target: &FakePeer, deadline: Instant) -> Result<Vec<u8>, OpenFailure> {
        const STEP: &str = "RoomMeta read";
        self.ctl.open_threads
            .lock()
            .unwrap()
            .insert(std::thread::current().id());
        self.ctl.metas.lock().unwrap().push(target.addr);
        let plan = self
            .ctl
            .meta_ctl
            .lock()
            .unwrap()
            .plans
            .get(&target.addr)
            .cloned();
        if self.ctl.wait_meta(target.addr, deadline) {
            return Err(OpenFailure::TimedOut(STEP));
        }
        if let Some(Err(detail)) = plan {
            return Err(OpenFailure::Failed {
                step: STEP,
                detail: detail.to_owned(),
            });
        }
        Ok(vec![target.addr as u8; 8])
    }

    fn release_link(&self, peer_id: u64, link_gen: u64, handles: FakeHandles) {
        if (handles.peer, handles.gen) != (peer_id, link_gen) {
            self.ctl.faults.lock().unwrap().push(format!(
                "handles for ({}, {}) handed back as ({peer_id}, {link_gen})",
                handles.peer, handles.gen
            ));
        }
        if self.ctl.live.lock().unwrap().remove(&peer_id).is_none() {
            self.ctl
                .faults
                .lock()
                .unwrap()
                .push(format!("link ({peer_id}, {link_gen}) released twice or never handed out"));
        }
        self.ctl.released.lock().unwrap().push((peer_id, link_gen));
    }

    fn build_server(
        &self,
        service: ServiceId,
        _meta: &[u8],
        deadline: Instant,
        still_wanted: &dyn Fn() -> bool,
    ) -> Result<FakeServerHandles, ServerBuildFailure> {
        self.ctl.run_server_build(service, deadline, still_wanted)
    }

    fn start_server_advertising(&self, handles: &FakeServerHandles) -> Result<(), String> {
        let mut st = self.ctl.server_ctl.lock().unwrap();
        if !st.live.contains_key(&handles.id) {
            self.ctl
                .faults
                .lock()
                .unwrap()
                .push(format!("reuse start on released server {}", handles.id));
        }
        st.reuse_starts += 1;
        if st.reuse_fail {
            return Err("fake reuse StartAdvertising failed".to_owned());
        }
        Ok(())
    }

    fn stop_server_advertising(&self, _handles: &FakeServerHandles) {
        self.ctl.server_ctl.lock().unwrap().stopped_adv += 1;
    }

    fn release_server(&self, handles: FakeServerHandles) {
        let mut st = self.ctl.server_ctl.lock().unwrap();
        if st.live.remove(&handles.id) != Some(handles.service) {
            self.ctl
                .faults
                .lock()
                .unwrap()
                .push(format!(
                    "server handle {} (service {}) released twice or mismatched",
                    handles.id, handles.service
                ));
        }
        st.released.push(handles.id);
    }
}

/// 轮询到条件成立或超时；超时返回 false（由调用方断言失败）。
pub(crate) fn wait_until(deadline: Duration, mut cond: impl FnMut() -> bool) -> bool {
    let start = Instant::now();
    while !cond() {
        if start.elapsed() >= deadline {
            return false;
        }
        std::thread::sleep(Duration::from_millis(2));
    }
    true
}

pub(crate) struct Rig {
    pub(crate) core: Arc<BackendCore<FakeTransport>>,
    pub(crate) fake: Arc<FakeControl>,
    pub(crate) rx: Receiver<BlePlatformEvent>,
    /// `next_matching` 跳过的未匹配事件暂存在这里，绝不吞掉；所有读取助手按原到达顺序读取（含乱序完成场景）。
    pending: RefCell<VecDeque<BlePlatformEvent>>,
}

pub(crate) fn rig(role: Role, timings: Timings) -> Rig {
    rig_starting_at(role, timings, BleAdapterState::PoweredOn)
}

/// 后端一建出来就是 `state`（启动时没读到射频的用例从 PoweredOff 起步）。
pub(crate) fn rig_starting_at(role: Role, timings: Timings, state: BleAdapterState) -> Rig {
    let (transport, fake) = FakeTransport::new();
    let (tx, rx) = mpsc::channel();
    let core = Arc::new(BackendCore::new(
        role,
        timings,
        Arc::new(transport),
        tx,
        state,
    ));
    Rig { core, fake, rx, pending: RefCell::new(VecDeque::new()) }
}

/// 指定发送线程池上限的测试夹具（供反例测试构造单写线程队头阻塞对照）。
pub(crate) fn rig_with_send_workers(
    role: Role,
    timings: Timings,
    max_send_workers: usize,
) -> Rig {
    let (transport, fake) = FakeTransport::new();
    let (tx, rx) = mpsc::channel();
    let core = Arc::new(BackendCore::new_with_send_workers(
        role,
        timings,
        Arc::new(transport),
        tx,
        BleAdapterState::PoweredOn,
        max_send_workers,
    ));
    Rig { core, fake, rx, pending: RefCell::new(VecDeque::new()) }
}

/// 启动时没读到射频的 Central 后端。
pub(crate) fn central_with_state(state: BleAdapterState, timings: Timings) -> Rig {
    let rig = rig_starting_at(Role::Central, timings, state);
    assert!(!rig.core.is_peripheral());
    rig
}

/// 被扣住的写要跨好几个断言，所以多数用例给宽裕的 `STUCK` 超时；专测超时的用例单独给短值。
pub(crate) fn peripheral(send_timeout: Duration) -> Rig {
    rig(
        Role::Peripheral,
        Timings {
            send_timeout,
            ..Timings::for_tests()
        },
    )
}

pub(crate) fn central_with(timings: Timings) -> Rig {
    let rig = rig(Role::Central, timings);
    assert!(!rig.core.is_peripheral());
    rig
}

pub(crate) fn subscriptions(clients: &[(&str, u32)]) -> Vec<SubscribedClientInfo<FakeTarget>> {
    clients
        .iter()
        .map(|(key, id)| SubscribedClientInfo {
            key: (*key).to_owned(),
            target: FakeTarget { id: *id },
            mtu_payload: 244,
        })
        .collect()
}

pub(crate) fn frag(flags: u8, seq: u8, idx: u8, total: u8, payload: u8, len: usize) -> Vec<u8> {
    let mut f = vec![flags, seq, idx, total];
    f.extend(std::iter::repeat(payload).take(len));
    f
}

impl Rig {
    /// 报一批在场客户端，返回 key → peer_id。新连上的客户端会各发一条 `PeerConnected`。
    pub(crate) fn subscribe(&self, clients: &[(&str, u32)]) -> HashMap<String, u64> {
        let keys: Vec<&str> = clients.iter().map(|(k, _)| *k).collect();
        self.core
            .on_subscriptions_changed(subscriptions(clients));
        let mut by_key = HashMap::new();
        for key in keys {
            match self.next("PeerConnected") {
                BlePlatformEvent::PeerConnected { peer_id, mtu_payload } => {
                    assert_eq!(mtu_payload, 244);
                    by_key.insert(key.to_owned(), peer_id);
                }
                other => panic!("expected PeerConnected for {key}, got {other:?}"),
            }
        }
        by_key
    }

    /// 等一条 `PeerConnected` 并返回它的 peer_id（只新增了一个客户端时用）。
    pub(crate) fn expect_connected(&self) -> u64 {
        match self.next("PeerConnected") {
            BlePlatformEvent::PeerConnected { peer_id, .. } => peer_id,
            other => panic!("expected PeerConnected, got {other:?}"),
        }
    }

    pub(crate) fn next(&self, what: &str) -> BlePlatformEvent {
        if let Some(ev) = self.pending.borrow_mut().pop_front() {
            return ev;
        }
        match self.rx.recv_timeout(WAIT) {
            Ok(ev) => ev,
            Err(mpsc::RecvTimeoutError::Timeout) => panic!("timed out waiting for {what}"),
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                panic!("event channel closed while waiting for {what}")
            }
        }
    }

    /// 最多等待 `timeout` 取出下一条事件（先消费暂存区）；不 panic，供需要检查隔离失败的反例共用。
    pub(crate) fn next_within(
        &self,
        timeout: Duration,
    ) -> Result<BlePlatformEvent, mpsc::RecvTimeoutError> {
        if let Some(ev) = self.pending.borrow_mut().pop_front() {
            return Ok(ev);
        }
        self.rx.recv_timeout(timeout)
    }

    /// 等满足 `pred` 的事件：先在暂存的未消费事件里找（保持其余暂存事件原顺序），再从通道取；
    /// 跳过的事件压入暂存尾部而不丢弃，后续 `next` / `next_matching` / `drain` / `quiet` 都能读到它们。
    pub(crate) fn next_matching(
        &self,
        what: &str,
        pred: impl Fn(&BlePlatformEvent) -> bool,
    ) -> BlePlatformEvent {
        loop {
            {
                let mut pending = self.pending.borrow_mut();
                if let Some(idx) = pending.iter().position(|e| pred(e)) {
                    return pending.remove(idx).expect("index checked");
                }
            }
            match self.rx.recv_timeout(WAIT) {
                Ok(ev) => {
                    if pred(&ev) {
                        return ev;
                    }
                    self.pending.borrow_mut().push_back(ev);
                }
                Err(mpsc::RecvTimeoutError::Timeout) => panic!("timed out waiting for {what}"),
                Err(mpsc::RecvTimeoutError::Disconnected) => {
                    panic!("event channel closed while waiting for {what}")
                }
            }
        }
    }

    pub(crate) fn ready(&self, peer: u64) {
        match self.next("ReadyToWrite") {
            BlePlatformEvent::ReadyToWrite { peer_id } => {
                assert_eq!(peer_id, peer, "ReadyToWrite went to the wrong peer")
            }
            other => panic!("expected ReadyToWrite for {peer}, got {other:?}"),
        }
    }

    /// 等齐 n 条 `ReadyToWrite`，返回它们的 peer_id 集合。并发的对端谁先完成不固定，
    /// 所以并发场景只断言集合，不断言顺序。
    pub(crate) fn ready_set(&self, n: usize) -> HashSet<u64> {
        let mut set = HashSet::new();
        for _ in 0..n {
            match self.next("ReadyToWrite") {
                BlePlatformEvent::ReadyToWrite { peer_id } => {
                    assert!(set.insert(peer_id), "peer {peer_id} got ReadyToWrite twice")
                }
                other => panic!("expected ReadyToWrite, got {other:?}"),
            }
        }
        set
    }

    /// 等齐 n 条 `ReadyToWrite`，允许其他事件（例如另一对端的超时 `PeerDisconnected`）
    /// 先到达并留在暂存缓冲区，不因并发事件乱序误判失败。
    pub(crate) fn ready_set_matching(&self, n: usize) -> HashSet<u64> {
        let mut set = HashSet::new();
        for _ in 0..n {
            match self.next_matching("ReadyToWrite", |e| {
                matches!(e, BlePlatformEvent::ReadyToWrite { .. })
            }) {
                BlePlatformEvent::ReadyToWrite { peer_id } => {
                    assert!(set.insert(peer_id), "peer {peer_id} got ReadyToWrite twice")
                }
                other => panic!("expected ReadyToWrite, got {other:?}"),
            }
        }
        set
    }

    /// 等某个目标上的平台写真正开始执行（被扣住的写用它确认已经卡在线程池里）。
    pub(crate) fn wait_active(&self, target: u32, count: usize) {
        assert!(
            wait_until(WAIT, || self.fake.active_for(target) == count),
            "platform write on {target} never started (active = {})",
            self.fake.active_for(target)
        );
    }

    pub(crate) fn disconnect_reason(&self, peer: u64) -> String {
        match self.next_matching("PeerDisconnected", |e| {
            matches!(e, BlePlatformEvent::PeerDisconnected { peer_id, .. } if *peer_id == peer)
        }) {
            BlePlatformEvent::PeerDisconnected { reason, .. } => reason,
            other => panic!("expected PeerDisconnected for {peer}, got {other:?}"),
        }
    }

    /// 等某个对端的 `PeerConnected` 并返回它的 MTU 载荷。
    pub(crate) fn expect_link_up(&self, peer: u64) -> i32 {
        match self.next_matching("PeerConnected", |e| {
            matches!(e, BlePlatformEvent::PeerConnected { peer_id, .. } if *peer_id == peer)
        }) {
            BlePlatformEvent::PeerConnected { mtu_payload, .. } => mtu_payload,
            other => panic!("expected PeerConnected for {peer}, got {other:?}"),
        }
    }

    /// 等某个地址对应对端的 `PeerDiscovered`，返回元数据。
    pub(crate) fn expect_discovered(&self, peer: u64) -> Vec<u8> {
        match self.next_matching("PeerDiscovered", |e| {
            matches!(e, BlePlatformEvent::PeerDiscovered { peer_id, .. } if *peer_id == peer)
        }) {
            BlePlatformEvent::PeerDiscovered { meta_bytes, .. } => meta_bytes,
            other => panic!("expected PeerDiscovered for {peer}, got {other:?}"),
        }
    }

    /// 把通道里剩下的事件全部取出来（给「全程没有多余事件」类断言用）。
    pub(crate) fn drain(&self) -> Vec<BlePlatformEvent> {
        let mut out: Vec<BlePlatformEvent> = self.pending.borrow_mut().drain(..).collect();
        while let Ok(ev) = self.rx.try_recv() {
            out.push(ev);
        }
        out
    }

    pub(crate) fn quiet(&self, what: &str) {
        if let Some(ev) = self.pending.borrow().front() {
            panic!("unexpected buffered event while {what}: {ev:?}");
        }
        match self.rx.recv_timeout(QUIET) {
            Err(mpsc::RecvTimeoutError::Timeout) => {}
            Ok(ev) => panic!("unexpected event while {what}: {ev:?}"),
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                panic!("event channel closed while {what}")
            }
        }
    }

    pub(crate) fn write(&self, peer: u64, bytes: &[u8]) -> BleWriteResult {
        self.core.write_fragment(peer, bytes)
    }

    // ----- Central：地址簿 / 扫描 / 建链 ---------------------------------

    /// Central：直接登记一个地址簿条目（相当于「扫到过」），返回它的 peer_id。不发任何事件。
    pub(crate) fn admit(&self, addr: u64) -> u64 {
        let peer = self.core.admit_peer(addr, SERVICE, FakePeer { addr });
        assert!(self.drain().is_empty(), "admitting a peer emits nothing");
        peer
    }

    /// Central：开始一次扫描，返回代次。
    pub(crate) fn scan(&self) -> u64 {
        self.core.start_scan(SERVICE).expect("central role")
    }

    /// Central：报一条广告（相当于 watcher 的 `Received` 回调）。
    pub(crate) fn discover(&self, scan_gen: u64, addr: u64) {
        self.core
            .discover(scan_gen, addr, Some(-50), SERVICE, FakePeer { addr });
    }

    /// Central：发起建链并等它连上，返回这条链路的写句柄。
    pub(crate) fn open(&self, peer: u64) -> FakeLink {
        assert!(self.core.open_link(peer), "open_link must be accepted");
        self.expect_link_up(peer);
        self.fake.link_of(peer).expect("the fake handed out a link")
    }

    /// 收尾：两个线程池的线程都退出、替身没发现不一致（句柄带着错的代次还回来、还了两次）。
    /// 链路还开着的用例到这里为止；链路全都摘掉的用例再加一句 [`Self::all_released`]。
    pub(crate) fn settled(&self) {
        assert!(
            wait_until(WAIT, || {
                let s = self.core.send_pool_stats();
                let l = self.core.link_pool_stats();
                s.workers == 0 && l.workers == 0
            }),
            "pool threads must exit: send {:?} link {:?}",
            self.core.send_pool_stats(),
            self.core.link_pool_stats()
        );
        assert!(self.fake.faults().is_empty(), "{:?}", self.fake.faults());
    }

    /// 等归还账本恰好变成 `expected`。`PeerDisconnected` 是在状态锁里发出的，句柄要等调用方
    /// 放锁之后才交给传输层归还；写失败那条路径的归还在发送线程池的线程上，测试线程收到
    /// 断链事件时账本可能还没记上（Windows runner 上就是这样红的）。所以读账本一律先等。
    pub(crate) fn expect_released(&self, expected: &[(u64, u64)], what: &str) {
        assert!(
            wait_until(WAIT, || self.fake.released() == expected),
            "{what}: released {:?}, expected {:?}",
            self.fake.released(),
            expected
        );
    }

    /// 链路全都摘掉之后：适配层手里一份句柄都不剩。
    pub(crate) fn all_released(&self) {
        self.settled();
        assert!(
            self.fake.live_handles().is_empty(),
            "adapter still holds link handles: {:?}",
            self.fake.live_handles()
        );
    }
}

pub(crate) fn disconnected(ev: &BlePlatformEvent, peer: u64) -> bool {
    matches!(ev, BlePlatformEvent::PeerDisconnected { peer_id, .. } if *peer_id == peer)
}

/// Central 用例统一使用的扫描目标服务 UUID（随便一个 128-bit 值）。
pub(crate) const SERVICE: super::ServiceId = 0x0747_efea_4b19_54f9_b3ab_2bb9_2058_3bd7;
/// 另一个房间：换扫描目标的用例用它区分「旧房间的对端」。
pub(crate) const OTHER_SERVICE: super::ServiceId = 0x1111_2222_3333_4444_5555_6666_7777_8888;

/// 等事件的宽裕上限：只在真出问题时才会等到这么久。
pub(crate) const WAIT: Duration = Duration::from_secs(30);

/// 「不该有事件」的观察窗口；窗口内线程调度抖动不会制造出假事件，只会漏掉迟到的真事件，
/// 所以断言的都是「按设计根本不会来」的事件。
pub(crate) const QUIET: Duration = Duration::from_millis(250);
/// 被扣住的写要跨好几个断言时用的写超时：与 `WAIT` 对齐，避免 CI 负载抖动触发意外超时。
pub(crate) const STUCK: Duration = WAIT;
