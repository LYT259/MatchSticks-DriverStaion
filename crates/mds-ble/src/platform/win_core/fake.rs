//! 可控的 WinRT 替身，只给离线测试用。
//!
//! 它记录每一次平台写的发起顺序，并允许测试把某个对端的写「扣住」直到显式放行，
//! 或者预先安排一个结局。被扣住的写等到超时会像真实传输一样报超时。

use super::backend::Transport;
use super::send::{SendFailure, SendOutcome};
use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) struct FakeTarget {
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
    held: Mutex<Held>,
    wake: Condvar,
    threads_seen: Mutex<HashSet<std::thread::ThreadId>>,
}

impl FakeControl {
    fn begin(&self, target: u32, bytes: &[u8]) {
        self.threads_seen
            .lock()
            .unwrap()
            .insert(std::thread::current().id());
        *self
            .active
            .lock()
            .unwrap()
            .entry(target)
            .or_default() += 1;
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
        self.active.lock().unwrap().get(&target).copied().unwrap_or(0)
    }

    /// 所有目标上此刻正在执行的平台写总数。
    pub(crate) fn total_active(&self) -> usize {
        self.active.lock().unwrap().values().sum()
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
}

pub(crate) struct FakeTransport {
    pub(crate) ctl: Arc<FakeControl>,
}

impl FakeTransport {
    pub(crate) fn new() -> (Self, Arc<FakeControl>) {
        let ctl = Arc::new(FakeControl {
            started: Mutex::new(Vec::new()),
            active: Mutex::new(HashMap::new()),
            held: Mutex::new(Held::default()),
            wake: Condvar::new(),
            threads_seen: Mutex::new(HashSet::new()),
        });
        (
            Self {
                ctl: Arc::clone(&ctl),
            },
            ctl,
        )
    }
}

impl Transport for FakeTransport {
    type NotifyTarget = FakeTarget;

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
