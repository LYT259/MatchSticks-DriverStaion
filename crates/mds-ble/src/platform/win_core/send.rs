//! 每对端一片在途的发送门闩。
//!
//! 门闩只回答两件事：这一片收不收（[`SendScheduler::submit`]），以及迟到的完成回调还算不算数
//! （[`SendScheduler::finish`]）。门闩随链路建立而开、随链路消失而关；关掉再开是一次新的
//! 代次，旧代次的在途完成自然失效，不会串到新链路上。

use std::collections::HashMap;

/// 一次平台写的结局。核心据此决定发 `ReadyToWrite` 还是断链。
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum SendOutcome {
    Delivered,
    Failed(SendFailure),
}

/// 平台写失败的原因分类。每一种都对应显式断链，但原因要能区分开，
/// 上层日志与离线测试据此分辨「暂时拥塞 / 超时 / 退订 / 真实断链」。
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum SendFailure {
    /// 等待完成超过超时并被取消：这一片是否送达不可知。BT-SAR 把重复片当链路损坏，
    /// 所以绝不重发，直接断链。
    TimedOut,
    /// 对端已退订：通知被以拒绝访问驳回，或客户端已不在订阅列表。
    Unsubscribed,
    /// 对端不可达或已断开，这一片确定没有送达。
    Disconnected,
    /// 平台以协议错误等理由拒绝了这一片，送达与否不可知。
    Rejected(&'static str),
    /// 发起就失败，这一片肯定没有发出。
    StartFailed(String),
    /// 后端任务没派发出去（线程池已停机或已满），这一片肯定没有发出。
    DispatchFailed,
}

impl SendFailure {
    pub(crate) fn reason(&self) -> String {
        match self {
            Self::TimedOut => "platform write timed out and was cancelled; link dropped fail-closed".to_owned(),
            Self::Unsubscribed => "peer unsubscribed before the fragment could be delivered".to_owned(),
            Self::Disconnected => "peer unreachable or disconnected during write".to_owned(),
            Self::Rejected(what) => format!("platform write rejected ({what}); link dropped fail-closed"),
            Self::StartFailed(detail) => format!("platform write failed to start: {detail}"),
            Self::DispatchFailed => "platform write could not be dispatched; backend is shutting down or saturated".to_owned(),
        }
    }
}

/// `write_fragment` 提交一片的结果。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Submit {
    /// 收下了，`job` 是这一片的在途编号，完成回调必须带同一个编号。
    Accept { job: u64 },
    /// 上一片还在途，这一片没收，等该对端的 `ReadyToWrite` 后重发。
    Backpressured,
    /// 链路不存在。
    Unavailable,
}

/// 完成回调的处理结果。
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Completion {
    /// 迟到或对不上号：链路已关、代次已换或编号不符，什么都不做。
    Stale,
    Delivered,
    Failed(SendFailure),
}

#[derive(Default)]
pub(crate) struct SendScheduler {
    gates: HashMap<u64, Gate>,
    next_job: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Gate {
    in_flight: Option<u64>,
}

impl SendScheduler {
    /// 链路可用：开一道新门闩。重复调用等于重开，旧代次的在途完成从此失效。
    pub(crate) fn open(&mut self, peer_id: u64) {
        self.gates.insert(peer_id, Gate { in_flight: None });
    }

    /// 链路消失：关门。返回它之前是否开着。
    pub(crate) fn close(&mut self, peer_id: u64) -> bool {
        self.gates.remove(&peer_id).is_some()
    }

    pub(crate) fn close_all(&mut self) {
        self.gates.clear();
    }

    pub(crate) fn is_open(&self, peer_id: u64) -> bool {
        self.gates.contains_key(&peer_id)
    }

    #[cfg(test)]
    pub(crate) fn in_flight(&self, peer_id: u64) -> bool {
        self.gates
            .get(&peer_id)
            .is_some_and(|g| g.in_flight.is_some())
    }

    pub(crate) fn submit(&mut self, peer_id: u64) -> Submit {
        let Some(gate) = self.gates.get_mut(&peer_id) else {
            return Submit::Unavailable;
        };
        if gate.in_flight.is_some() {
            return Submit::Backpressured;
        }
        // 编号从 1 起、单调递增；关掉重开后的门闩拿到的一定是更大的编号。
        self.next_job = self.next_job.wrapping_add(1).max(1);
        gate.in_flight = Some(self.next_job);
        Submit::Accept { job: self.next_job }
    }

    pub(crate) fn finish(&mut self, peer_id: u64, job: u64, outcome: SendOutcome) -> Completion {
        let Some(gate) = self.gates.get_mut(&peer_id) else {
            return Completion::Stale;
        };
        if gate.in_flight != Some(job) {
            return Completion::Stale;
        }
        gate.in_flight = None;
        match outcome {
            SendOutcome::Delivered => Completion::Delivered,
            SendOutcome::Failed(f) => Completion::Failed(f),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gate_backpressures_while_in_flight_and_accepts_again_after_completion() {
        let mut s = SendScheduler::default();
        assert_eq!(s.submit(7), Submit::Unavailable, "no link yet");
        s.open(7);
        let Submit::Accept { job: first } = s.submit(7) else {
            panic!("first fragment must be accepted");
        };
        assert_eq!(s.submit(7), Submit::Backpressured);
        assert_eq!(s.submit(7), Submit::Backpressured);
        assert!(s.in_flight(7));
        assert_eq!(s.finish(7, first, SendOutcome::Delivered), Completion::Delivered);
        assert!(!s.in_flight(7));
        let Submit::Accept { job: second } = s.submit(7) else {
            panic!("next fragment accepted after completion");
        };
        assert!(second > first, "job ids are monotonic");
    }

    #[test]
    fn late_completion_from_closed_or_reopened_gate_is_stale() {
        let mut s = SendScheduler::default();
        s.open(3);
        let Submit::Accept { job: old } = s.submit(3) else { panic!() };
        assert!(s.close(3));
        // 关门后才到的完成：丢弃，不得发 ReadyToWrite。
        assert_eq!(s.finish(3, old, SendOutcome::Delivered), Completion::Stale);
        assert_eq!(s.finish(3, old, SendOutcome::Failed(SendFailure::TimedOut)), Completion::Stale);

        // 重开是新代次：旧编号一律失效，哪怕新门闩上正好也有在途。
        s.open(3);
        let Submit::Accept { job: new } = s.submit(3) else { panic!() };
        assert_ne!(old, new);
        assert_eq!(s.finish(3, old, SendOutcome::Delivered), Completion::Stale);
        assert!(s.in_flight(3), "stale completion must not clear the new in-flight write");
        assert_eq!(s.finish(3, old, SendOutcome::Failed(SendFailure::Disconnected)), Completion::Stale);
        assert!(s.in_flight(3));
        assert_eq!(s.finish(3, new, SendOutcome::Delivered), Completion::Delivered);
    }

    #[test]
    fn wrong_job_id_or_unknown_peer_is_stale() {
        let mut s = SendScheduler::default();
        s.open(1);
        s.open(2);
        let Submit::Accept { job: j1 } = s.submit(1) else { panic!() };
        let Submit::Accept { job: j2 } = s.submit(2) else { panic!() };
        assert_ne!(j1, j2);
        assert_eq!(s.finish(1, j2, SendOutcome::Delivered), Completion::Stale, "peer 1's gate must not accept peer 2's job id");
        assert_eq!(s.finish(99, j1, SendOutcome::Delivered), Completion::Stale);
        assert!(s.in_flight(1) && s.in_flight(2), "nothing was cleared");
        assert_eq!(s.finish(2, j2, SendOutcome::Failed(SendFailure::Unsubscribed)), Completion::Failed(SendFailure::Unsubscribed));
        assert_eq!(s.finish(2, j2, SendOutcome::Delivered), Completion::Stale, "double completion is stale");
    }

    #[test]
    fn failure_reasons_are_distinguishable() {
        let reasons: Vec<String> = [
            SendFailure::TimedOut,
            SendFailure::Unsubscribed,
            SendFailure::Disconnected,
            SendFailure::Rejected("ProtocolError"),
            SendFailure::StartFailed("boom".to_owned()),
            SendFailure::DispatchFailed,
        ]
        .into_iter()
        .map(|f| f.reason())
        .collect();
        for (i, a) in reasons.iter().enumerate() {
            for b in &reasons[i + 1..] {
                assert_ne!(a, b, "each failure class needs its own reason text");
            }
        }
        assert!(reasons[0].contains("timed out"));
        assert!(reasons[1].contains("unsubscribed"));
        assert!(reasons[2].contains("disconnected"));
    }
}
