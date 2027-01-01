//! 后端核心：`BlePlatformBackend` 里所有不能阻塞调用线程、不能让对端互相拖累的决策都在这里。
//!
//! 调用线程（Swift FFI 锁内、CLI 主泵线程）只会短暂拿一下状态锁、克隆句柄、把平台 I/O 丢给
//! 线程池；所有 WinRT 等待都发生在线程池的工作线程上。完成回调按「对端 + 代次 / 在途编号」
//! 对号，关掉或换代之后的链路对迟到的回调一律不认。
//!
//! 这个文件放两种角色共用的部分：状态锁、射频状态、Peripheral 的订阅花名册与收片、以及
//! 写路径。Central 的地址簿、链路表、建链与扫描流程在 [`super::links`]。

use crate::{BleAdapterState, BlePlatformEvent, BleWriteResult};
use std::collections::{HashMap, HashSet};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use super::adapter::Recovery;
use super::adv::{AdvState, ServerBuildFailure};
use super::links::LinkTable;
use super::pool::WorkerPool;
#[cfg(test)]
use super::pool::PoolStats;
use super::roster::ClientRoster;
use super::send::{Completion, SendFailure, SendOutcome, SendScheduler, Submit};
use super::{
    OpenFailure, OpenedLink, ServiceId, Timings, MAX_LINK_QUEUE, MAX_LINK_WORKERS, MAX_POOL_QUEUE,
    MAX_SEND_WORKERS,
};

/// 平台 I/O 抽象：`windows.rs` 用 WinRT 实现，离线测试用可控替身实现。
pub(crate) trait Transport: Send + Sync + 'static {
    /// Peripheral 已订阅客户端的发送目标（通知特征 + 客户端句柄），核心不解读。
    type NotifyTarget: Clone + Send + 'static;
    /// Central 一条已打开链路的写句柄（带响应写的特征），核心不解读。
    type Link: Clone + Send + 'static;
    /// Central：怎么找到对端（地址、地址类型、服务与特征的 UUID），核心不解读。
    type Target: Clone + Send + 'static;
    /// Central 一条已打开链路的全部平台句柄。链路摘掉时核心把它交还给 [`Transport::release_link`]。
    type Handles: Send + 'static;
    /// Peripheral 建好的 GATT 服务与回调句柄（由核心跨 stop_advertising 缓存复用）。
    type ServerHandles: Clone + Send + 'static;

    /// 向单个已订阅客户端发一片通知，阻塞到完成或超时。
    /// 只在发送线程池的工作线程上调用；实现不得再回头调用核心。
    fn notify(&self, target: &Self::NotifyTarget, bytes: &[u8], timeout: Duration) -> SendOutcome;

    /// Central：向远端特征写一片（带响应），阻塞到完成或超时。调用约束同 `notify`。
    fn write(&self, link: &Self::Link, bytes: &[u8], timeout: Duration) -> SendOutcome;

    /// Central 建链的全部平台步骤（解析设备 / 服务 / 特征、注册回调、写 CCCD 订阅），
    /// 在链路线程池的工作线程上阻塞到 `deadline`。
    ///
    /// 每个平台步骤之前先调 `still_wanted()`：返回 false 表示这次建链已经作废，实现必须立刻
    /// 收手、释放已拿到的句柄并返回 [`OpenFailure::Cancelled`]。最后一步之后不必再核对——
    /// 核心拿到结果会自己核对代次，作废时经 [`Transport::release_link`] 把句柄要回去。
    /// 实现不得回头调用核心的任何其他方法。
    fn open_link(
        &self,
        target: &Self::Target,
        peer_id: u64,
        link_gen: u64,
        deadline: Instant,
        still_wanted: &dyn Fn() -> bool,
    ) -> Result<OpenedLink<Self::Link, Self::Handles>, OpenFailure>;

    /// Central 扫描发现：连上去读 `RoomMeta`。读完必须把连接完全放开——不留
    /// `MaintainConnection`、不留设备句柄；要连等 `open_link` 时再建。
    fn read_meta(&self, target: &Self::Target, deadline: Instant) -> Result<Vec<u8>, OpenFailure>;

    /// Central：核心已经摘掉这条链路，适配层释放它的回调与句柄。必须很快返回，不得在
    /// 调用线程上等待平台 I/O；需要等待的收尾（例如清 CCCD）由实现自己丢到后台
    /// （可以经 [`BackendCore::offload`]）。调用时核心不持锁。
    fn release_link(&self, peer_id: u64, link_gen: u64, handles: Self::Handles);

    /// Peripheral 首次建树 GATT 服务（`CreateAsync` + 3× `CreateCharacteristicAsync`）并在成功时
    /// `StartAdvertising`。只在链路线程池工作线程上调用，阻塞到 `deadline`。
    /// 每个平台步骤之前核对 `still_wanted()`，为 false 立即收手并返回 `ServerBuildFailure::Cancelled`；
    /// 任何 `Err` 路径实现必须自己清理已创建的半成品 provider / 特征回调，不留下孤儿句柄。
    /// 实现不得回头调用核心的其他方法。
    fn build_server(
        &self,
        service: ServiceId,
        meta: &[u8],
        deadline: Instant,
        still_wanted: &dyn Fn() -> bool,
    ) -> Result<Self::ServerHandles, ServerBuildFailure>;

    /// 对已建好的 GATT provider 重新启动 / 更新广播参数（同步非 `*Async` WinRT 方法，调用很快）。
    fn start_server_advertising(&self, handles: &Self::ServerHandles) -> Result<(), String>;

    /// 只停广播，不拆 GATT 服务与订阅客户端。
    fn stop_server_advertising(&self, handles: &Self::ServerHandles);

    /// 彻底释放一套 Peripheral GATT 服务句柄（注销特征回调并 StopAdvertising），不等待 `*Async`。
    fn release_server(&self, handles: Self::ServerHandles);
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

/// 一次平台写的目标：Peripheral 是「通知特征 + 客户端」，Central 是写特征。
enum SendTarget<L, C> {
    Notify(C),
    Write(L),
}

pub(super) struct CoreState<T: Transport> {
    pub(super) shut_down: bool,
    pub(super) adapter_state: BleAdapterState,
    pub(super) next_peer_id: u64,
    roster: ClientRoster,
    clients: HashMap<u64, ClientEntry<T::NotifyTarget>>,
    /// Central 的地址簿与链路表（Peripheral 不用）。
    pub(super) central: LinkTable<T>,
    pub(super) send: SendScheduler,
    /// 后台恢复的预算（射频重探、扫描自动重启），见 [`super::adapter`]。
    pub(super) recovery: Recovery,
    /// Peripheral GATT 服务建树与复用状态（#593）。
    pub(super) adv: AdvState<T::ServerHandles>,
}

pub(crate) struct BackendCore<T: Transport> {
    pub(super) role: Role,
    pub(super) timings: Timings,
    pub(super) transport: Arc<T>,
    pub(super) events: Sender<BlePlatformEvent>,
    pub(super) state: Mutex<CoreState<T>>,
    send_pool: WorkerPool,
    /// 建链、读元数据与句柄收尾都排在这里：线程与排队都有上限。
    pub(super) link_pool: WorkerPool,
}

pub(super) fn emit(events: &Sender<BlePlatformEvent>, event: BlePlatformEvent) {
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
        Self::new_inner(
            role,
            timings,
            transport,
            events,
            adapter_state,
            MAX_SEND_WORKERS,
        )
    }

    #[cfg(test)]
    pub(crate) fn new_with_send_workers(
        role: Role,
        timings: Timings,
        transport: Arc<T>,
        events: Sender<BlePlatformEvent>,
        adapter_state: BleAdapterState,
        max_send_workers: usize,
    ) -> Self {
        Self::new_inner(
            role,
            timings,
            transport,
            events,
            adapter_state,
            max_send_workers,
        )
    }

    fn new_inner(
        role: Role,
        timings: Timings,
        transport: Arc<T>,
        events: Sender<BlePlatformEvent>,
        adapter_state: BleAdapterState,
        max_send_workers: usize,
    ) -> Self {
        let send_pool = WorkerPool::new(
            "mds-ble-win-send",
            max_send_workers,
            MAX_POOL_QUEUE,
            timings.worker_idle,
        );
        let link_pool = WorkerPool::new(
            "mds-ble-win-link",
            MAX_LINK_WORKERS,
            MAX_LINK_QUEUE,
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
                central: LinkTable::default(),
                send: SendScheduler::default(),
                recovery: Recovery::default(),
                adv: AdvState::default(),
            }),
            send_pool,
            link_pool,
        }
    }

    pub(super) fn lock(&self) -> MutexGuard<'_, CoreState<T>> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// 平台传输层。适配层偶尔需要拿回它（例如把自己登记成收尾的执行方）。
    #[cfg(target_os = "windows")]
    pub(crate) fn transport(&self) -> &Arc<T> {
        &self.transport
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
    /// 发送门闩、作废在途写，Central 侧把在建与已打开的链路全部退回地址簿并释放句柄。
    pub(crate) fn adapter_state_changed(&self, new: BleAdapterState) {
        let mut openings = Vec::new();
        let mut handles = Vec::new();
        {
            let mut st = self.lock();
            if st.shut_down || st.adapter_state == new {
                return;
            }
            st.adapter_state = new;
            if new != BleAdapterState::PoweredOn {
                st.central.stop_scan();
                st.adv.gen = st.adv.gen.wrapping_add(1).max(1);
                st.adv.building_gen = None;
                st.adv.building_service = None;
                st.send.close_all();
                let (o, h) = st.central.demote_all();
                openings = o;
                handles = h;
            }
            emit(&self.events, BlePlatformEvent::AdapterStateChanged(new));
        }
        for peer_id in openings {
            emit(
                &self.events,
                BlePlatformEvent::PeerDisconnected {
                    peer_id,
                    reason: format!("open_link cancelled: Bluetooth adapter is {new:?}"),
                },
            );
        }
        for (peer_id, gen, h) in handles {
            emit(
                &self.events,
                BlePlatformEvent::PeerDisconnected {
                    peer_id,
                    reason: format!("Bluetooth adapter is {new:?}; link dropped"),
                },
            );
            self.transport.release_link(peer_id, gen, h);
        }
    }

    /// 向一个对端写一片。永不阻塞——平台写在发送线程池上等。
    ///
    /// - `Accepted`：这一片已接管，完成时只给这个对端发 `ReadyToWrite`，失败则显式断链。
    /// - `Backpressured`：上一片还在途，这一片没收；等该对端的 `ReadyToWrite` 后重发同一片。
    /// - `Unavailable`：链路不存在（没订阅 / 没打开 / 已断 / 后端停机 / 射频不可用）。
    ///
    /// 线程池连排队都排不下时这一片肯定没发出：按 `Accepted` 返回，但随即（返回之前）就按
    /// 失败显式断链（原因写明 dispatch 失败），绝不悄悄吞掉，也不返回 `Backpressured`——
    /// 该对端此刻没有在途的写，等不来 `ReadyToWrite`。
    pub(crate) fn write_fragment(
        self: &Arc<Self>,
        peer_id: u64,
        fragment: &[u8],
    ) -> BleWriteResult {
        if fragment.is_empty() {
            return BleWriteResult::Unavailable;
        }
        let mut st = self.lock();
        if st.shut_down || st.adapter_state != BleAdapterState::PoweredOn {
            return BleWriteResult::Unavailable;
        }
        let target = match self.role {
            Role::Peripheral => {
                if !st.roster.subscribed_ids.contains(&peer_id) {
                    return BleWriteResult::Unavailable;
                }
                let Some(client) = st.clients.get(&peer_id) else {
                    return BleWriteResult::Unavailable;
                };
                SendTarget::Notify(client.target.clone())
            }
            Role::Central => {
                let Some(link) = st.central.write_handle(peer_id) else {
                    return BleWriteResult::Unavailable;
                };
                SendTarget::Write(link)
            }
        };
        // 射频关过一次之后门闩是关着的；链路仍然有效就重新开一道（新代次）。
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

    /// Peripheral：某个已订阅客户端协商出的可载荷字节数（不在场时为 `None`）。
    pub(crate) fn client_mtu(&self, peer_id: u64) -> Option<i32> {
        self.lock()
            .clients
            .get(&peer_id)
            .map(|c| c.mtu_payload)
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
    /// Central 的 `close_link` 走 [`Self::tear_link`]（[`super::links`]）。
    pub(crate) fn close_client(&self, peer_id: u64) {
        if self.role != Role::Peripheral {
            return;
        }
        let mut st = self.lock();
        st.roster.close_local(peer_id);
        st.clients.remove(&peer_id);
        st.send.close(peer_id);
    }

    /// 停机：此后不再发任何事件，迟到的回调一律丢弃，线程池排空后退出。
    /// Central 已打开的链路句柄同步交还传输层（此刻不再清 CCCD）。
    pub(crate) fn shutdown(&self) {
        let (handles, server) = {
            let mut st = self.lock();
            st.shut_down = true;
            st.send.close_all();
            st.clients.clear();
            st.roster = ClientRoster::default();
            st.adv.gen = st.adv.gen.wrapping_add(1).max(1);
            st.adv.building_gen = None;
            st.adv.building_service = None;
            st.adv.server_service = None;
            (st.central.demote_all().1, st.adv.server.take())
        };
        for (peer_id, gen, h) in handles {
            self.transport.release_link(peer_id, gen, h);
        }
        if let Some(s) = server {
            self.transport.release_server(s);
        }
        self.send_pool.shutdown();
        self.link_pool.shutdown();
    }

    /// 发送线程池的即时读数（线程上限、排队与拒收数），测试据此断言上限与回收。
    #[cfg(test)]
    pub(crate) fn send_pool_stats(&self) -> PoolStats {
        self.send_pool.stats()
    }

    fn dispatch_send(
        self: &Arc<Self>,
        peer_id: u64,
        job: u64,
        target: SendTarget<T::Link, T::NotifyTarget>,
        bytes: Vec<u8>,
    ) {
        let core = Arc::clone(self);
        let transport = Arc::clone(&self.transport);
        let timeout = self.timings.send_timeout;
        let submitted = self.send_pool.submit(Box::new(move || {
            // 每个对端的写只占自己那一个线程池位；别的对端各有各的门闩与任务，互不排队。
            let outcome = match &target {
                SendTarget::Notify(target) => transport.notify(target, &bytes, timeout),
                SendTarget::Write(link) => transport.write(link, &bytes, timeout),
            };
            core.complete_send(peer_id, job, outcome);
        }));
        if submitted.is_err() {
            // 线程池拒收：这一片肯定没有发出，按失败处理而不是悄悄吞掉。
            self.complete_send(peer_id, job, SendOutcome::Failed(SendFailure::DispatchFailed));
        }
    }

    fn complete_send(&self, peer_id: u64, job: u64, outcome: SendOutcome) {
        // 适配层的句柄释放要放锁之后做。
        let mut release = None;
        {
            let mut st = self.lock();
            if st.shut_down {
                return;
            }
            match st.send.finish(peer_id, job, outcome) {
                Completion::Stale => {}
                Completion::Delivered => {
                    emit(&self.events, BlePlatformEvent::ReadyToWrite { peer_id })
                }
                Completion::Failed(failure) => {
                    match self.role {
                        Role::Central => {
                            // 摘掉这条链路（远端断开、本地关闭、写失败同一条清理路径），
                            // 句柄放锁之后还给传输层。
                            let torn = super::links::tear_link_locked(
                                &mut st,
                                &self.events,
                                peer_id,
                                None,
                                &failure.reason(),
                            );
                            release = torn.release;
                        }
                        Role::Peripheral => {
                            st.send.close(peer_id);
                            // 写失败的客户端按 fail-closed 撤销：摘掉并闩住，
                            // 直到它真正退订再重新订阅才算一条新连接。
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
        }
        if let Some((gen, handles)) = release {
            self.transport.release_link(peer_id, gen, handles);
        }
    }
}

impl<T: Transport> Drop for BackendCore<T> {
    fn drop(&mut self) {
        // 没显式 shutdown 就被丢弃：同样关门、作废在途，并丢弃尚未开始的排队任务，
        // 打破「排队任务持有核心」的引用环，让线程自然退出。
        let (handles, server) = {
            let mut st = self.lock();
            st.shut_down = true;
            st.send.close_all();
            st.adv.server_service = None;
            (st.central.demote_all().1, st.adv.server.take())
        };
        for (peer_id, gen, h) in handles {
            self.transport.release_link(peer_id, gen, h);
        }
        if let Some(s) = server {
            self.transport.release_server(s);
        }
        self.send_pool.discard_queued();
        self.link_pool.discard_queued();
    }
}
