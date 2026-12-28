//! 后端核心：`BlePlatformBackend` 里所有不能阻塞调用线程、不能让对端互相拖累的决策都在这里。
//!
//! 调用线程（Swift FFI 锁内、CLI 主泵线程）只会短暂拿一下状态锁、克隆句柄、把平台写丢给
//! 发送线程池；所有 WinRT 等待都发生在线程池的工作线程上。完成回调按「对端 + 在途编号」
//! 对号，关掉或换代之后的链路对迟到的回调一律不认。

use crate::{BleAdapterState, BlePlatformEvent, BleWriteResult};
use std::collections::{HashMap, HashSet};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use super::pool::WorkerPool;
#[cfg(test)]
use super::pool::PoolStats;
use super::roster::ClientRoster;
use super::send::{Completion, SendFailure, SendOutcome, SendScheduler, Submit};
use super::{Timings, MAX_POOL_QUEUE, MAX_SEND_WORKERS};

/// 平台 I/O 抽象：`windows.rs` 用 WinRT 实现，离线测试用可控替身实现。
pub(crate) trait Transport: Send + Sync + 'static {
    /// Peripheral 已订阅客户端的发送目标（通知特征 + 客户端句柄），核心不解读。
    type NotifyTarget: Clone + Send + 'static;

    /// 向单个已订阅客户端发一片通知，阻塞到完成或超时。
    /// 只在发送线程池的工作线程上调用；实现不得再回头调用核心。
    fn notify(&self, target: &Self::NotifyTarget, bytes: &[u8], timeout: Duration) -> SendOutcome;
}

/// 平台报上来的一个在场订阅客户端。
pub(crate) struct SubscribedClientInfo<C> {
    pub(crate) key: String,
    pub(crate) target: C,
    pub(crate) mtu_payload: i32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Role {
    Peripheral,
    Central,
}

struct ClientEntry<C> {
    target: C,
    mtu_payload: i32,
}

struct CoreState<T: Transport> {
    shut_down: bool,
    adapter_state: BleAdapterState,
    next_peer_id: u64,
    roster: ClientRoster,
    clients: HashMap<u64, ClientEntry<T::NotifyTarget>>,
    send: SendScheduler,
}

pub(crate) struct BackendCore<T: Transport> {
    role: Role,
    timings: Timings,
    transport: Arc<T>,
    events: Sender<BlePlatformEvent>,
    state: Mutex<CoreState<T>>,
    send_pool: WorkerPool,
}

fn emit(events: &Sender<BlePlatformEvent>, event: BlePlatformEvent) {
    // 通道是无界的，发送不会阻塞；接收端已经走了就当没这回事。
    let _ = events.send(event);
}

impl<T: Transport> BackendCore<T> {
    pub(crate) fn new(
        role: Role,
        timings: Timings,
        transport: Arc<T>,
        events: Sender<BlePlatformEvent>,
        adapter_state: BleAdapterState,
    ) -> Self {
        let send_pool = WorkerPool::new(
            "mds-ble-win-send",
            MAX_SEND_WORKERS,
            MAX_POOL_QUEUE,
            timings.worker_idle,
        );
        Self {
            role,
            timings,
            transport,
            events,
            state: Mutex::new(CoreState {
                shut_down: false,
                adapter_state,
                next_peer_id: 10,
                roster: ClientRoster::default(),
                clients: HashMap::new(),
                send: SendScheduler::default(),
            }),
            send_pool,
        }
    }

    fn lock(&self) -> MutexGuard<'_, CoreState<T>> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    #[cfg(test)]
    pub(crate) fn is_peripheral(&self) -> bool {
        self.role == Role::Peripheral
    }

    pub(crate) fn adapter_state(&self) -> BleAdapterState {
        self.lock().adapter_state
    }

    #[cfg(test)]
    pub(crate) fn is_shut_down(&self) -> bool {
        self.lock().shut_down
    }

    /// 平台报来新的射频状态。状态确实变了才向上层发事件；蓝牙不可用时顺手关掉所有
    /// 发送门闩，在途写的完成从此作废。
    pub(crate) fn adapter_state_changed(&self, new: BleAdapterState) {
        let mut st = self.lock();
        if st.shut_down || st.adapter_state == new {
            return;
        }
        st.adapter_state = new;
        if new != BleAdapterState::PoweredOn {
            st.send.close_all();
        }
        emit(&self.events, BlePlatformEvent::AdapterStateChanged(new));
    }

    /// Peripheral：向一个已订阅客户端写一片。永不阻塞——平台写在发送线程池上等。
    pub(crate) fn write_fragment(
        self: &Arc<Self>,
        peer_id: u64,
        fragment: &[u8],
    ) -> BleWriteResult {
        if fragment.is_empty() || self.role != Role::Peripheral {
            return BleWriteResult::Unavailable;
        }
        let mut st = self.lock();
        if st.shut_down || st.adapter_state != BleAdapterState::PoweredOn {
            return BleWriteResult::Unavailable;
        }
        if !st.roster.subscribed_ids.contains(&peer_id) {
            return BleWriteResult::Unavailable;
        }
        let Some(client) = st.clients.get(&peer_id) else {
            return BleWriteResult::Unavailable;
        };
        let target = client.target.clone();
        // 射频关过一次之后门闩是关着的；客户端仍订阅着就重新开一道（新代次）。
        if !st.send.is_open(peer_id) {
            st.send.open(peer_id);
        }
        let job = match st.send.submit(peer_id) {
            Submit::Accept { job } => job,
            Submit::Backpressured => return BleWriteResult::Backpressured,
            Submit::Unavailable => return BleWriteResult::Unavailable,
        };
        drop(st);
        self.dispatch_send(peer_id, job, target, fragment.to_vec());
        BleWriteResult::Accepted
    }

    /// 平台的订阅列表变了（`SubscribedClientsChanged`）。新连上的发 `PeerConnected`，
    /// 离开的发 `PeerDisconnected`；离开的在途通知从此作废。
    pub(crate) fn on_subscriptions_changed(
        &self,
        present: Vec<SubscribedClientInfo<T::NotifyTarget>>,
    ) {
        let present_keys: Vec<String> = present.iter().map(|c| c.key.clone()).collect();
        let mut st = self.lock();
        if st.shut_down {
            return;
        }
        let (added, removed) = {
            // 同一把锁内拆开借用：花名册与下一个 peer_id 是互不相干的两块状态。
            let st = &mut *st;
            st.roster
                .reconcile_subscriptions(&present_keys, &mut st.next_peer_id)
        };
        let active: HashSet<u64> = st.roster.subscribed_ids.iter().copied().collect();
        st.clients.retain(|pid, _| active.contains(pid));
        let mut mtu_by_pid: HashMap<u64, i32> = HashMap::new();
        for info in present {
            let Some(pid) = st
                .roster
                .key_to_id
                .get(&info.key)
                .copied()
                .filter(|pid| active.contains(pid))
            else {
                continue;
            };
            mtu_by_pid.insert(pid, info.mtu_payload);
            st.clients.insert(
                pid,
                ClientEntry {
                    target: info.target,
                    mtu_payload: info.mtu_payload,
                },
            );
        }
        for pid in &removed {
            st.send.close(*pid);
            emit(
                &self.events,
                BlePlatformEvent::PeerDisconnected {
                    peer_id: *pid,
                    reason: "WinRT SubscribedClientsChanged removed client".to_owned(),
                },
            );
        }
        for pid in &added {
            st.send.open(*pid);
            emit(
                &self.events,
                BlePlatformEvent::PeerConnected {
                    peer_id: *pid,
                    mtu_payload: mtu_by_pid.get(pid).copied().unwrap_or(20),
                },
            );
        }
    }

    /// Peripheral：收到一个带写请求，按身份决定收不收。收到返回 true。
    pub(crate) fn deliver_inbound(&self, key: &str, bytes: Vec<u8>) -> bool {
        let mut st = self.lock();
        if st.shut_down || bytes.is_empty() {
            return false;
        }
        let Some(pid) = ({
            // 同一把锁内拆开借用：花名册与下一个 peer_id 是互不相干的两块状态。
            let st = &mut *st;
            st.roster.allows_inbound_from(key, &mut st.next_peer_id)
        }) else {
            return false;
        };
        emit(
            &self.events,
            BlePlatformEvent::FragmentReceived {
                peer_id: pid,
                bytes,
            },
        );
        true
    }

    /// Peripheral：本地软件撤销一个客户端（WinRT 踢不掉单个 Central）。
    pub(crate) fn close_link(&self, peer_id: u64) {
        if self.role != Role::Peripheral {
            return;
        }
        let mut st = self.lock();
        st.roster.close_local(peer_id);
        st.clients.remove(&peer_id);
        st.send.close(peer_id);
    }

    pub(crate) fn client_mtu(&self, peer_id: u64) -> Option<i32> {
        self.lock()
            .clients
            .get(&peer_id)
            .map(|c| c.mtu_payload)
    }

    /// 停机：此后不再发任何事件，迟到的回调一律丢弃，线程池排空后退出。
    pub(crate) fn shutdown(&self) {
        let mut st = self.lock();
        st.shut_down = true;
        st.send.close_all();
        st.clients.clear();
        st.roster = ClientRoster::default();
        drop(st);
        self.send_pool.shutdown();
    }

    /// 发送线程池的即时读数（线程上限、排队与拒收数），供限流与测试断言。
    #[cfg(test)]
    pub(crate) fn send_pool_stats(&self) -> PoolStats {
        self.send_pool.stats()
    }

    fn dispatch_send(
        self: &Arc<Self>,
        peer_id: u64,
        job: u64,
        target: T::NotifyTarget,
        bytes: Vec<u8>,
    ) {
        let core = Arc::clone(self);
        let transport = Arc::clone(&self.transport);
        let timeout = self.timings.send_timeout;
        let submitted = self.send_pool.submit(Box::new(move || {
            let outcome = transport.notify(&target, &bytes, timeout);
            core.complete_send(peer_id, job, outcome);
        }));
        if submitted.is_err() {
            // 线程池拒收：这一片肯定没有发出，按失败处理而不是悄悄吞掉。
            self.complete_send(peer_id, job, SendOutcome::Failed(SendFailure::DispatchFailed));
        }
    }

    fn complete_send(&self, peer_id: u64, job: u64, outcome: SendOutcome) {
        let mut st = self.lock();
        if st.shut_down {
            return;
        }
        match st.send.finish(peer_id, job, outcome) {
            Completion::Stale => {}
            Completion::Delivered => emit(
                &self.events,
                BlePlatformEvent::ReadyToWrite { peer_id },
            ),
            Completion::Failed(failure) => {
                // 写失败的链路按 fail-closed 撤销：门闩关掉、客户端摘掉并闩住，
                // 直到它真正退订再重新订阅才算一条新连接。
                st.send.close(peer_id);
                st.roster.close_local(peer_id);
                st.clients.remove(&peer_id);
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

impl<T: Transport> Drop for BackendCore<T> {
    fn drop(&mut self) {
        // 没显式 shutdown 就被丢弃：同样关门、作废在途，并丢弃尚未开始的排队任务，
        // 打破「排队任务持有核心」的引用环，让线程自然退出。
        {
            let mut st = self.lock();
            st.shut_down = true;
            st.send.close_all();
        }
        self.send_pool.discard_queued();
    }
}
