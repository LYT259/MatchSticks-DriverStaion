//! Peripheral 广播与 GATT 服务建树的调度核心（#593）。
//!
//! 首次 `start_advertising`（以及换了服务 UUID）只登记「开始建树」就把受理结果交还调用线程；
//! `CreateAsync`、3× `CreateCharacteristicAsync` 与 `StartAdvertisingWithParameters` 全部在有界的
//! 链路线程池工作线程上跑，调用线程（Swift FFI `box.lock` 内）绝不等待 WinRT。
//!
//! 每次建树与每次 `stop_advertising` 都推进 `gen`：
//! - 建树途中上层停播、换目标、射频关闭或后端停机都会推进 `gen`（或置 `shut_down`），建树任务在步骤之间
//!   通过 `still_wanted` 立即收手；即便建树任务在最后一刻仍返回了 `Ok`，核心落地时也会因 `gen` 不符
//!   把句柄原样经 `release_server` 交还，不发任何失败事件。
//! - 同一服务正在建树时重复的 `start_advertising` 幂等返回 `true`，不重复建树。
//! - 已建好同服务 provider 后的再广播走 `start_server_advertising`（同步非异步 WinRT 方法，不等），
//!   不拆 GATT 服务与已订阅客户端。
//! - 非取消的异步建树失败发出一次 `AdvertisingFailed`；若错误属于适配器级别（射频关 / 策略禁用 / 不支持），
//!   同时按 `adapter_state_changed` 像射频事件一样上报适配器状态。

use crate::{BleAdapterState, BleAdvertisingFailReason, BlePlatformEvent};
use std::sync::Arc;
use std::time::Instant;

use super::backend::{emit, BackendCore, Role, Transport};
use super::ServiceId;

/// Peripheral 首次建树失败原因（传给上层的事件类别 + 诊断文本）。
#[derive(Debug)]
pub(crate) enum ServerBuildFailure {
    /// 步骤之间发现这次建树已作废（停播 / 换代 / 射频关闭 / 停机）。
    Cancelled,
    /// 某一步超时或被总期限截断。
    TimedOut {
        kind: BleAdvertisingFailReason,
        step: &'static str,
    },
    /// 某一步以错误结束；`adapter_state` 是适配器级别错误的映射（`None` 表示只代表本次操作失败）。
    Failed {
        kind: BleAdvertisingFailReason,
        step: &'static str,
        detail: String,
        adapter_state: Option<BleAdapterState>,
    },
}

impl ServerBuildFailure {
    pub(crate) fn reason(&self) -> String {
        match self {
            Self::Cancelled => "GATT service build was cancelled".to_owned(),
            Self::TimedOut { step, .. } => {
                format!("WinRT peripheral setup timed out during {step}")
            }
            Self::Failed { step, detail, .. } => {
                format!("WinRT peripheral setup failed during {step}: {detail}")
            }
        }
    }

    pub(crate) fn event_reason(&self) -> BleAdvertisingFailReason {
        match self {
            Self::Cancelled => BleAdvertisingFailReason::GattSetupFailed,
            Self::TimedOut { kind, .. } | Self::Failed { kind, .. } => *kind,
        }
    }

    pub(crate) fn adapter_state(&self) -> Option<BleAdapterState> {
        match self {
            Self::Failed { adapter_state, .. } => *adapter_state,
            Self::Cancelled | Self::TimedOut { .. } => None,
        }
    }

    pub(crate) fn is_cancelled(&self) -> bool {
        matches!(self, Self::Cancelled)
    }
}

/// Peripheral 广播簿记（随核心状态锁保护）。`H` 是 `Transport::ServerHandles`。
pub(super) struct AdvState<H> {
    pub(super) gen: u64,
    pub(super) building_gen: Option<u64>,
    pub(super) building_service: Option<ServiceId>,
    pub(super) server: Option<H>,
    pub(super) server_service: Option<ServiceId>,
}

impl<H> Default for AdvState<H> {
    fn default() -> Self {
        Self {
            gen: 0,
            building_gen: None,
            building_service: None,
            server: None,
            server_service: None,
        }
    }
}

enum StartAction<H> {
    AlreadyBuilding,
    Reuse(H),
    Build { gen: u64 },
}

impl<T: Transport> BackendCore<T> {
    /// Peripheral：启动（或重新启动）广播。立即返回，绝不在调用线程上等 `CreateAsync` /
    /// `CreateCharacteristicAsync`。返回 `true` 表示已受理（同服务复用成功、正在建树或新建树已排上池）；
    /// 返回 `false` 表示当场拒绝（角色不对 / 射频非 PoweredOn / 停机 / 线程池排满，或同服务复用启动失败），
    /// 返回 `false` 时不发异步 `AdvertisingFailed`。
    pub(crate) fn start_advertising(self: &Arc<Self>, service: ServiceId, meta: &[u8]) -> bool {
        if self.role != Role::Peripheral {
            return false;
        }
        let action = {
            let mut st = self.lock();
            if st.shut_down || st.adapter_state != BleAdapterState::PoweredOn {
                return false;
            }
            let same_build_live = st.adv.building_gen.is_some_and(|bg| {
                st.adv.gen == bg && st.adv.building_service == Some(service)
            });
            if same_build_live {
                StartAction::AlreadyBuilding
            } else if st.adv.building_gen.is_none() && st.adv.server_service == Some(service) {
                match st.adv.server.clone() {
                    Some(handles) => StartAction::Reuse(handles),
                    None => {
                        st.adv.gen = st.adv.gen.wrapping_add(1).max(1);
                        let gen = st.adv.gen;
                        st.adv.building_gen = Some(gen);
                        st.adv.building_service = Some(service);
                        StartAction::Build { gen }
                    }
                }
            } else {
                st.adv.gen = st.adv.gen.wrapping_add(1).max(1);
                let gen = st.adv.gen;
                st.adv.building_gen = Some(gen);
                st.adv.building_service = Some(service);
                StartAction::Build { gen }
            }
        };

        match action {
            StartAction::AlreadyBuilding => true,
            StartAction::Reuse(handles) => {
                match self.transport.start_server_advertising(&handles) {
                    Ok(()) => true,
                    Err(detail) => {
                        emit(
                            &self.events,
                            BlePlatformEvent::Log(format!(
                                "Windows StartAdvertising (reuse provider) failed: {detail}"
                            )),
                        );
                        false
                    }
                }
            }
            StartAction::Build { gen } => {
                let core = Arc::clone(self);
                let transport = Arc::clone(&self.transport);
                let timeout = self.timings.gatt_build_timeout;
                let meta = meta.to_vec();
                let submitted = self.link_pool.submit(Box::new(move || {
                    let deadline = Instant::now() + timeout;
                    let result = transport.build_server(
                        service,
                        &meta,
                        deadline,
                        &|| core.server_build_still_wanted(gen),
                    );
                    core.settle_server_build(gen, service, result);
                }));
                if submitted.is_err() {
                    // 线程池已停机或连排队都排不下：当场返回 false（上层同步走 advertisingFailed），
                    // 不伪装成已受理后异步失败。
                    let mut st = self.lock();
                    if st.adv.building_gen == Some(gen) {
                        st.adv.building_gen = None;
                        st.adv.building_service = None;
                    }
                    emit(
                        &self.events,
                        BlePlatformEvent::Log(
                            "Windows Peripheral GATT build could not be scheduled; worker pool full or stopped"
                                .to_owned(),
                        ),
                    );
                    return false;
                }
                true
            }
        }
    }

    /// Peripheral：停止广播但保留已建好的 GATT 服务与订阅客户端供下次复用；同时作废在途建树
    /// （其迟到完成会被静默释放句柄，绝不发 `AdvertisingFailed`）。
    pub(crate) fn stop_advertising(&self) {
        if self.role != Role::Peripheral {
            return;
        }
        let server = {
            let mut st = self.lock();
            st.adv.gen = st.adv.gen.wrapping_add(1).max(1);
            st.adv.building_gen = None;
            st.adv.building_service = None;
            st.adv.server.clone()
        };
        if let Some(handles) = server {
            self.transport.stop_server_advertising(&handles);
        }
    }

    fn server_build_still_wanted(&self, gen: u64) -> bool {
        let st = self.lock();
        !st.shut_down && st.adapter_state == BleAdapterState::PoweredOn && st.adv.gen == gen
    }

    fn settle_server_build(
        &self,
        gen: u64,
        service: ServiceId,
        result: Result<T::ServerHandles, ServerBuildFailure>,
    ) {
        let mut to_release: Vec<T::ServerHandles> = Vec::new();
        let mut adapter_error: Option<BleAdapterState> = None;
        let mut fail_reason: Option<BleAdvertisingFailReason> = None;
        let mut log_msg: Option<String> = None;
        let mut ok = false;
        {
            let mut st = self.lock();
            let still_current = !st.shut_down
                && st.adapter_state == BleAdapterState::PoweredOn
                && st.adv.gen == gen;
            if st.adv.building_gen == Some(gen) {
                st.adv.building_gen = None;
                st.adv.building_service = None;
            }
            if !still_current {
                // 建树期间上层停播 / 换代 / 射频关了：迟到成功只归还句柄，迟到失败静默丢弃（#593）。
                if let Ok(handles) = result {
                    to_release.push(handles);
                }
            } else {
                match result {
                    Ok(handles) => {
                        if let Some(old) = st.adv.server.replace(handles) {
                            to_release.push(old);
                        }
                        st.adv.server_service = Some(service);
                        ok = true;
                    }
                    Err(failure) => {
                        log_msg = Some(format!("Windows StartAdvertising failed: {}", failure.reason()));
                        if !failure.is_cancelled() {
                            fail_reason = Some(failure.event_reason());
                            adapter_error = failure.adapter_state();
                        }
                    }
                }
            }
        }

        for handles in to_release {
            self.transport.release_server(handles);
        }
        if ok {
            emit(
                &self.events,
                BlePlatformEvent::Log(
                    "Windows Peripheral GATT service built and advertising started".to_owned(),
                ),
            );
        } else if let Some(reason) = fail_reason {
            emit(&self.events, BlePlatformEvent::AdvertisingFailed { reason });
            if let Some(msg) = log_msg {
                emit(&self.events, BlePlatformEvent::Log(msg));
            }
            if let Some(state) = adapter_error {
                self.adapter_state_changed(state);
            }
        } else if let Some(msg) = log_msg {
            emit(&self.events, BlePlatformEvent::Log(msg));
        }
    }

    /// 测试断言用：当前核心缓存的同服务 provider 是否可直接复用。
    #[cfg(test)]
    pub(crate) fn has_cached_server_for(&self, service: ServiceId) -> bool {
        let st = self.lock();
        st.adv.server.is_some() && st.adv.server_service == Some(service)
    }
}
