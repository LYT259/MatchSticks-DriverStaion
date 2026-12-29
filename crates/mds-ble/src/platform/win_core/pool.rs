//! 有界工作线程池。
//!
//! 线程数、排队任务数都有上限；线程按需创建、空闲一段时间后退出；停机后不再受理新任务，
//! 已排队的任务跑完后线程才退出。任务本身不得再假设自己跑在哪条线程上。

use std::collections::VecDeque;
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::time::Duration;

type Job = Box<dyn FnOnce() + Send>;

struct PoolQueue {
    jobs: VecDeque<Job>,
    /// 停机后置为 false：不再受理新任务，排空的线程直接退出。
    accepting: bool,
    /// 已创建且尚未退出的线程数。
    workers: usize,
    /// 正在等任务的线程数。
    idle: usize,
    peak_workers: usize,
    rejected: usize,
}

struct PoolShared {
    queue: Mutex<PoolQueue>,
    wake: Condvar,
}

/// 线程池的即时读数，测试据此断言线程上限与回收。
#[cfg(test)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct PoolStats {
    /// 存活线程数（含正在执行任务与空闲等待的）。
    pub workers: usize,
    /// 其中正在等待任务的线程数。
    pub idle: usize,
    /// 历史最高存活线程数。
    pub peak_workers: usize,
    /// 已排队、尚未开始执行的任务数。
    pub queued: usize,
    /// 被拒收的任务数。
    pub rejected: usize,
}

pub(crate) struct WorkerPool {
    name: &'static str,
    max_workers: usize,
    max_queue: usize,
    idle_timeout: Duration,
    shared: Arc<PoolShared>,
}

fn lock_queue(shared: &PoolShared) -> MutexGuard<'_, PoolQueue> {
    shared.queue.lock().unwrap_or_else(|e| e.into_inner())
}

impl WorkerPool {
    pub(crate) fn new(
        name: &'static str,
        max_workers: usize,
        max_queue: usize,
        idle_timeout: Duration,
    ) -> Self {
        Self {
            name,
            max_workers: max_workers.max(1),
            max_queue,
            idle_timeout,
            shared: Arc::new(PoolShared {
                queue: Mutex::new(PoolQueue {
                    jobs: VecDeque::new(),
                    accepting: true,
                    workers: 0,
                    idle: 0,
                    peak_workers: 0,
                    rejected: 0,
                }),
                wake: Condvar::new(),
            }),
        }
    }

    /// 提交一个任务。线程池已停机、队列已满或一条线程都起不来时把任务原样还给调用方，
    /// 由调用方决定是就地执行还是按「没发出」处理。
    pub(crate) fn submit(&self, job: Job) -> Result<(), Job> {
        let mut q = lock_queue(&self.shared);
        if !q.accepting || q.jobs.len() >= self.max_queue {
            q.rejected += 1;
            return Err(job);
        }
        // 有空闲线程就复用；否则在不超过上限的前提下补一条。
        if q.idle == 0 && q.workers < self.max_workers {
            let idle_timeout = self.idle_timeout;
            let spawned = std::thread::Builder::new()
                .name(self.name.to_owned())
                .spawn({
                    let shared = Arc::clone(&self.shared);
                    move || worker_loop(shared, idle_timeout)
                });
            match spawned {
                Ok(_) => {
                    q.workers += 1;
                    q.peak_workers = q.peak_workers.max(q.workers);
                }
                Err(_) if q.workers == 0 => {
                    // 一条线程都没有时任务会永远卡在队列里，所以这种情况直接拒收。
                    q.rejected += 1;
                    return Err(job);
                }
                Err(_) => {
                    // 还有别的线程在跑，交给它们即可。
                }
            }
        }
        q.jobs.push_back(job);
        drop(q);
        self.shared.wake.notify_one();
        Ok(())
    }

    /// 停止受理新任务；已在队列里的任务会被跑完，之后线程退出。
    pub(crate) fn shutdown(&self) {
        lock_queue(&self.shared).accepting = false;
        self.shared.wake.notify_all();
    }

    /// 停止受理新任务并丢弃尚未开始的任务（析构时用来打破「任务持有核心」的引用环）。
    pub(crate) fn discard_queued(&self) {
        let mut q = lock_queue(&self.shared);
        q.accepting = false;
        q.jobs.clear();
        drop(q);
        self.shared.wake.notify_all();
    }

    #[cfg(test)]
    pub(crate) fn stats(&self) -> PoolStats {
        let q = lock_queue(&self.shared);
        PoolStats {
            workers: q.workers,
            idle: q.idle,
            peak_workers: q.peak_workers,
            queued: q.jobs.len(),
            rejected: q.rejected,
        }
    }
}

fn worker_loop(shared: Arc<PoolShared>, idle_timeout: Duration) {
    loop {
        let job = {
            let mut q = lock_queue(&shared);
            loop {
                if let Some(job) = q.jobs.pop_front() {
                    break job;
                }
                if !q.accepting {
                    q.workers -= 1;
                    return;
                }
                q.idle += 1;
                let (guard, waited) = shared
                    .wake
                    .wait_timeout(q, idle_timeout)
                    .unwrap_or_else(|e| e.into_inner());
                q = guard;
                q.idle -= 1;
                // 空闲满一个周期且仍然没有任务：退出，把线程让出来。
                if waited.timed_out() && q.jobs.is_empty() {
                    q.workers -= 1;
                    return;
                }
            }
        };
        job();
    }
}

#[cfg(test)]
pub(crate) mod test_support {
    /// 轮询到条件成立或超时；超时返回 false（由调用方断言失败）。
    pub(crate) fn wait_until(deadline: std::time::Duration, mut cond: impl FnMut() -> bool) -> bool {
        let start = std::time::Instant::now();
        while !cond() {
            if start.elapsed() >= deadline {
                return false;
            }
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::test_support::wait_until;
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::mpsc;

    fn fast_pool(max_workers: usize) -> WorkerPool {
        WorkerPool::new("pool-test", max_workers, 64, Duration::from_millis(80))
    }

    /// `submit` 拒收时把任务原样退回，错误类型不是 `Debug`，所以用谓词断言。
    fn accepted(r: Result<(), Job>) -> bool {
        r.is_ok()
    }

    #[test]
    fn pool_never_exceeds_worker_bound_and_runs_every_job() {
        let pool = fast_pool(3);
        let running = Arc::new(AtomicUsize::new(0));
        let peak = Arc::new(AtomicUsize::new(0));
        let (tx, rx) = mpsc::channel();
        for i in 0..40 {
            let (running, peak, tx) = (running.clone(), peak.clone(), tx.clone());
            assert!(
                accepted(pool.submit(Box::new(move || {
                    let now = running.fetch_add(1, Ordering::SeqCst) + 1;
                    peak.fetch_max(now, Ordering::SeqCst);
                    std::thread::sleep(Duration::from_millis(5));
                    running.fetch_sub(1, Ordering::SeqCst);
                    let _ = tx.send(i);
                }))),
                "queue is deep enough for 40 jobs"
            );
        }
        // 40 个任务全部跑完，且同一时刻在跑的不超过线程上限。
        let mut seen = std::collections::HashSet::new();
        for _ in 0..40 {
            seen.insert(
                rx.recv_timeout(Duration::from_secs(30))
                    .expect("every job completes"),
            );
        }
        assert_eq!(seen.len(), 40);
        assert!(
            peak.load(Ordering::SeqCst) <= 3,
            "peak concurrent = {}",
            peak.load(Ordering::SeqCst)
        );
        let stats = pool.stats();
        assert!(
            stats.workers <= 3 && stats.peak_workers <= 3,
            "{stats:?}"
        );
        assert_eq!(stats.rejected, 0);
    }

    #[test]
    fn pool_idle_threads_exit_and_shutdown_rejects_new_jobs() {
        let pool = fast_pool(2);
        let (tx, rx) = mpsc::channel();
        assert!(
            accepted(pool.submit(Box::new(move || {
                let _ = tx.send(());
            }))),
            "first job accepted"
        );
        rx.recv_timeout(Duration::from_secs(30))
            .expect("job ran");
        // 空闲超过退出等待后线程自己退出。
        assert!(
            wait_until(Duration::from_secs(20), || pool.stats().workers == 0),
            "idle workers must exit: {:?}",
            pool.stats()
        );
        assert_eq!(pool.stats().peak_workers, 1);

        pool.shutdown();
        let rejected = pool.submit(Box::new(|| {}));
        assert!(rejected.is_err(), "no new job after shutdown");
        assert_eq!(pool.stats().rejected, 1);
    }

    #[test]
    fn shutdown_lets_queued_jobs_drain_before_threads_exit() {
        let pool = fast_pool(1);
        let (tx, rx) = mpsc::channel();
        // 第一条任务卡住，让后面的两条先排队。
        let (gate_tx, gate_rx) = mpsc::channel::<()>();
        assert!(
            accepted(pool.submit(Box::new(move || {
                gate_rx.recv_timeout(Duration::from_secs(30)).ok();
            }))),
            "job 0"
        );
        assert!(wait_until(Duration::from_secs(20), || {
            let s = pool.stats();
            s.workers == 1 && s.queued == 0
        }));
        for i in 1..=2 {
            let tx = tx.clone();
            assert!(
                accepted(pool.submit(Box::new(move || {
                    let _ = tx.send(i);
                }))),
                "queued job accepted"
            );
        }
        assert_eq!(pool.stats().queued, 2);
        // 停机后排队任务仍要跑完（句柄清理就靠这一条）。
        pool.shutdown();
        gate_tx.send(()).expect("release job 0");
        let mut drained = Vec::new();
        for _ in 0..2 {
            drained.push(
                rx.recv_timeout(Duration::from_secs(30))
                    .expect("queued job drained"),
            );
        }
        drained.sort_unstable();
        assert_eq!(drained, vec![1, 2]);
        assert!(wait_until(Duration::from_secs(20), || pool.stats().workers == 0));
    }

    #[test]
    fn full_queue_rejects_instead_of_growing_without_bound() {
        let pool = WorkerPool::new("pool-full", 1, 2, Duration::from_millis(80));
        let (gate_tx, gate_rx) = mpsc::channel::<()>();
        assert!(
            accepted(pool.submit(Box::new(move || {
                gate_rx.recv_timeout(Duration::from_secs(30)).ok();
            }))),
            "job 0"
        );
        // 等线程真的把第一条任务取走（队列空、线程在跑），再灌满队列。
        assert!(wait_until(Duration::from_secs(20), || {
            let s = pool.stats();
            s.workers == 1 && s.queued == 0
        }));
        for _ in 0..2 {
            assert!(pool.submit(Box::new(|| {})).is_ok());
        }
        let overflow = pool.submit(Box::new(|| {}));
        assert!(overflow.is_err(), "queue overflow must be rejected");
        assert_eq!(pool.stats().rejected, 1);
        gate_tx.send(()).expect("release job 0");
        assert!(wait_until(Duration::from_secs(20), || {
            let s = pool.stats();
            s.queued == 0 && s.workers == 0
        }));
    }
}
