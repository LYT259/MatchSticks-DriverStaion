//! 可控的 WinRT 替身，只给离线测试用。
//!
//! 它记录每一次平台写的发起顺序，并允许测试把某个对端的写「扣住」直到显式放行，
//! 或者预先安排一个结局。被扣住的写等到超时会像真实传输一样报超时。
//! Central 链路在测试里只是一个编号（`FakeLink`），由测试直接调用核心的 `link_opened`
//! 摆好；建链过程本身另有一组用例。

use super::backend::{BackendCore, Role, SubscribedClientInfo, Transport};
use super::send::{SendFailure, SendOutcome};
use super::Timings;
use crate::{BleAdapterState, BlePlatformEvent, BleWriteResult};
use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc::{self, Receiver};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) struct FakeTarget {
    pub(crate) id: u32,
}

/// Central 一条已打开链路的写句柄。`id` 同时是替身账本里的键。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) struct FakeLink {
    pub(crate) id: u32,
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

pub(crate) struct FakeControl {
    started: Mutex<Vec<SendRecord>>,
    active: Mutex<HashMap<u32, usize>>,
    peak_active: AtomicUsize,
    held: Mutex<Held>,
    wake: Condvar,
    threads_seen: Mutex<HashSet<std::thread::ThreadId>>,
    /// 适配层被核心告知「这条链路写失败了」的记录（peer_id, link_gen）。
    link_failures: Mutex<Vec<(u64, u64)>>,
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

    /// 适配层收到的「链路写失败」通知，按顺序。
    pub(crate) fn link_failures(&self) -> Vec<(u64, u64)> {
        self.link_failures.lock().unwrap().clone()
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
}

pub(crate) struct FakeTransport {
    pub(crate) ctl: Arc<FakeControl>,
}

impl FakeTransport {
    pub(crate) fn new() -> (Self, Arc<FakeControl>) {
        let ctl = Arc::new(FakeControl {
            started: Mutex::new(Vec::new()),
            active: Mutex::new(HashMap::new()),
            peak_active: AtomicUsize::new(0),
            held: Mutex::new(Held::default()),
            wake: Condvar::new(),
            threads_seen: Mutex::new(HashSet::new()),
            link_failures: Mutex::new(Vec::new()),
        });
        (Self { ctl: Arc::clone(&ctl) }, ctl)
    }
}

impl Transport for FakeTransport {
    type NotifyTarget = FakeTarget;
    type Link = FakeLink;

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

    fn link_write_failed(&self, peer_id: u64, link_gen: u64) {
        self.ctl
            .link_failures
            .lock()
            .unwrap()
            .push((peer_id, link_gen));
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
}

pub(crate) fn rig(role: Role, send_timeout: Duration) -> Rig {
    let (transport, fake) = FakeTransport::new();
    let (tx, rx) = mpsc::channel();
    let core = Arc::new(BackendCore::new(
        role,
        Timings {
            send_timeout,
            ..Timings::for_tests()
        },
        Arc::new(transport),
        tx,
        BleAdapterState::PoweredOn,
    ));
    Rig { core, fake, rx }
}

/// 被扣住的写要跨好几个断言，所以多数用例给 5 秒超时；专测超时的用例单独给短值。
pub(crate) fn peripheral(send_timeout: Duration) -> Rig {
    rig(Role::Peripheral, send_timeout)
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
        match self.rx.recv_timeout(WAIT) {
            Ok(ev) => ev,
            Err(mpsc::RecvTimeoutError::Timeout) => panic!("timed out waiting for {what}"),
            Err(mpsc::RecvTimeoutError::Disconnected) => panic!("event channel closed while waiting for {what}"),
        }
    }

    pub(crate) fn next_matching(
        &self,
        what: &str,
        pred: impl Fn(&BlePlatformEvent) -> bool,
    ) -> BlePlatformEvent {
        loop {
            let ev = self.next(what);
            if pred(&ev) {
                return ev;
            }
        }
    }

    pub(crate) fn ready(&self, peer: u64) {
        match self.next("ReadyToWrite") {
            BlePlatformEvent::ReadyToWrite { peer_id } => assert_eq!(peer_id, peer, "ReadyToWrite went to the wrong peer"),
            other => panic!("expected ReadyToWrite for {peer}, got {other:?}"),
        }
    }

    /// 等齐 n 条 `ReadyToWrite`，返回它们的 peer_id 集合。并发的对端谁先完成不固定，
    /// 所以并发场景只断言集合，不断言顺序。
    pub(crate) fn ready_set(&self, n: usize) -> std::collections::HashSet<u64> {
        let mut set = std::collections::HashSet::new();
        for _ in 0..n {
            match self.next("ReadyToWrite") {
                BlePlatformEvent::ReadyToWrite { peer_id } => assert!(set.insert(peer_id), "peer {peer_id} got ReadyToWrite twice"),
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

    /// 把通道里剩下的事件全部取出来（给「全程没有多余事件」类断言用）。
    pub(crate) fn drain(&self) -> Vec<BlePlatformEvent> {
        let mut out = Vec::new();
        while let Ok(ev) = self.rx.try_recv() {
            out.push(ev);
        }
        out
    }

    pub(crate) fn quiet(&self, what: &str) {
        match self.rx.recv_timeout(QUIET) {
            Err(mpsc::RecvTimeoutError::Timeout) => {}
            Ok(ev) => panic!("unexpected event while {what}: {ev:?}"),
            Err(mpsc::RecvTimeoutError::Disconnected) => panic!("event channel closed while {what}"),
        }
    }

    pub(crate) fn write(&self, peer: u64, bytes: &[u8]) -> BleWriteResult {
        self.core.write_fragment(peer, bytes)
    }

    /// Central：摆好一条已打开的链路（相当于 CCCD 订阅刚完成）。
    pub(crate) fn open_link(&self, peer: u64, link_gen: u64, link_id: u32) -> FakeLink {
        let link = FakeLink { id: link_id };
        self.core.link_opened(peer, link_gen, link, 244);
        link
    }
}

pub(crate) fn disconnected(ev: &BlePlatformEvent, peer: u64) -> bool {
    matches!(ev, BlePlatformEvent::PeerDisconnected { peer_id, .. } if *peer_id == peer)
}

/// 等事件的宽裕上限：只在真出问题时才会等到这么久。
pub(crate) const WAIT: Duration = Duration::from_secs(30);
/// 「不该有事件」的观察窗口；窗口内线程调度抖动不会制造出假事件，只会漏掉迟到的真事件，
/// 所以断言的都是「按设计根本不会来」的事件。
pub(crate) const QUIET: Duration = Duration::from_millis(250);
/// 被扣住的写要跨好几个断言时用的写超时。
pub(crate) const STUCK: Duration = Duration::from_secs(5);
