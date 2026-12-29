"""时间对齐：把各台电脑的单调时钟换算到同一个参考域，并带上可证明的误差上下界。

跨电脑的单调时钟不能直接相减。这里把「可核实的对齐证据」收敛成每个设备在每个时刻的偏移区间
  参考时刻 ∈ [t + lo(t), t + hi(t)]
区间的半宽就是对齐不确定度。没有证据就没有区间，跨机比较一律记「未验证」，不猜、不拿房主时间或墙钟顶替。

偏移的定义：off = 参考时刻 − 本机单调读数。每条证据是一条锚点 (at, off, err, src)：
  - probe：一台探针机向设备发 ping，设备在本机时钟 M 收到并立即回包；探针在 T1 发出、T2 收到回包。
    设备收到 ping 的真实时刻在 [T1, T2] 之间，于是 off = (T1+T2)/2 − M，err = (T2−T1)/2。
    全部在探针的时钟上量，不依赖任何一边的钟走得准；参考域是「探针机的单调时钟」，不是绝对时间。
  - ntp / ptp / gps / common-signal：外部参考源在本机时刻 M 读数为 R、误差 ±E，于是 off = R − M，err = E。
其余来源（房主时间轴、系统墙钟等）不可核实，只统计、不采用。

漂移假设：设备时钟相对参考域的速率偏差不超过 maxDriftPpm。这是假设，不是实测值，报告里照实标注。
锚点 i 对时刻 t 的约束：off(t) ∈ [o_i − e_i − ρ·|t − t_i|, o_i + e_i + ρ·|t − t_i|]。
相邻锚点的约束对不上（区间不相交）= 时钟跳变或锚点矛盾，记为时钟异常并分段，异常两侧互不外推。
"""
from __future__ import annotations

import bisect
import math

from .model import VERIFIABLE_SOURCES

PASS, FAIL, INCONCLUSIVE = "PASS", "FAIL", "INCONCLUSIVE"


class Anchor:
    __slots__ = ("at", "off", "err", "src", "ref")

    def __init__(self, at, off, err, src, ref=""):
        self.at = at      # 本机单调时刻（ns）
        self.off = off    # 参考 − 本机（ns）
        self.err = err    # ± 误差（ns）
        self.src = src
        self.ref = ref    # 参考域标识（探针机编号等）


def _expand(anchor, t, rho):
    drift = int(math.ceil(rho * abs(t - anchor.at)))  # 向上取整：漂移余量宁可多 1 ns，也不因浮点误差把区间收窄
    return (anchor.off - anchor.err - drift, anchor.off + anchor.err + drift)


def _overlap(a, b):
    return a[0] <= b[1] and b[0] <= a[1]


def _fmt_ms(ns_value):
    return "%.3f" % (ns_value / 1e6)


class Alignment:
    """一台设备的对齐证据。anchors 里可以混有不可核实来源的锚点，它们只进 unverified 计数。"""

    def __init__(self, anchors, max_drift_ppm, max_extrapolate_s):
        self.rho = max_drift_ppm * 1e-6
        self.max_extrapolate = int(max_extrapolate_s * 1e9)
        self.anomalies = []
        self.gaps = []             # 时钟异常的空档 (前一个锚点时刻, 后一个锚点时刻)：空档里事件属于哪一侧说不清
        self.unverified = [a for a in anchors if a.src not in VERIFIABLE_SOURCES]
        self.anchors = sorted((a for a in anchors if a.src in VERIFIABLE_SOURCES), key=lambda a: a.at)
        segments = []
        current = []
        for anchor in self.anchors:
            if current:
                previous = current[-1]
                span = _expand(previous, anchor.at, self.rho)
                if not _overlap(span, (anchor.off - anchor.err, anchor.off + anchor.err)):
                    jump = min(abs(anchor.off - span[0]), abs(anchor.off - span[1]))
                    self.anomalies.append({"at": anchor.at, "jumpNs": jump,
                                           "detail": "相邻两次对齐采样互相矛盾：偏移变了约 %s ms，超出误差与漂移能解释的范围" % _fmt_ms(jump)})
                    self.gaps.append((previous.at, anchor.at))
                    segments.append(current)
                    current = []
            current.append(anchor)
        if current:
            segments.append(current)
        self.segments = segments
        self._ats = [[a.at for a in seg] for seg in segments]
        self._starts = [seg[0].at for seg in segments]
        self._ends = [seg[-1].at for seg in segments]

    @property
    def verifiable(self):
        return bool(self.segments)

    def interval(self, t):
        """t 时刻的偏移区间 (lo, hi)；证据盖不到这个时刻，或 t 落在时钟异常的空档里时为 None。"""
        if not self.segments:
            return None
        if any(lo < t < hi for lo, hi in self.gaps):
            return None
        index = bisect.bisect_right(self._starts, t) - 1
        best = None
        for si in (index, index + 1):
            if si < 0 or si >= len(self.segments):
                continue
            seg, ats = self.segments[si], self._ats[si]
            if self._starts[si] <= t <= self._ends[si]:
                pos = bisect.bisect_right(ats, t) - 1
                left, right = seg[max(pos, 0)], seg[min(pos + 1, len(seg) - 1)]
                bounds = [_expand(left, t, self.rho)]
                if right is not left:
                    bounds.append(_expand(right, t, self.rho))
                inter = (max(b[0] for b in bounds), min(b[1] for b in bounds))
                return inter if inter[0] <= inter[1] else None
            anchor = seg[0] if t < self._starts[si] else seg[-1]
            distance = abs(t - anchor.at)
            if distance <= self.max_extrapolate:
                span = _expand(anchor, t, self.rho)
                if best is None or (span[1] - span[0]) < (best[1] - best[0]):
                    best = span
        return best

    def uncertainty(self, t):
        span = self.interval(t)
        return None if span is None else (span[1] - span[0]) / 2

    def inverse(self, ref_t, t_lo, t_hi):
        """参考时刻 → 本机时刻的估计（区间中点），只用于把一个时刻近似换算到这台设备的时钟上再查本机记录。
        换算结果自带对齐不确定度，调用方要把它当成区间用；证据盖不到时为 None。"""
        lo, hi = ref_interval(self, t_lo), ref_interval(self, t_hi)
        if lo is None or hi is None or not (lo[0] <= ref_t <= hi[1]):
            return None
        a, b = t_lo, t_hi
        while b - a > 1000:
            m = (a + b) // 2
            span = self.interval(m)
            if span is None:
                return None
            if m + (span[0] + span[1]) / 2 < ref_t:
                a = m
            else:
                b = m
        return (a + b) // 2

    def summary(self):
        return {"anchors": len(self.anchors), "segments": len(self.segments), "anomalies": self.anomalies,
                "unverifiedAnchors": len(self.unverified), "sources": sorted({a.src for a in self.anchors})}


def probe_anchors(ping_samples):
    """探针样本 → 锚点。ping_samples: [(T1, T2, M)]，全部为 ns。"""
    return [Anchor(at=m, off=(t1 + t2) // 2 - m, err=(t2 - t1) // 2, src="probe", ref="probe") for t1, t2, m in ping_samples]


def ref_interval(alignment, t):
    """本机时刻 t → 参考域区间 (lo, hi)；没有对齐证据时为 None。"""
    if alignment is None:
        return None
    span = alignment.interval(t)
    return None if span is None else (t + span[0], t + span[1])


# ---- 区间运算（全部是 ns 整数）----
def isub(a, b):
    """a − b 的区间。"""
    return (a[0] - b[1], a[1] - b[0])


def ispread(points):
    """一组区间各自的「最大值 − 最小值」的上下界：max T − min T ≥ max(lo) − min(hi)，≤ max(hi) − min(lo)。"""
    lo = max(p[0] for p in points) - min(p[1] for p in points)
    hi = max(p[1] for p in points) - min(p[0] for p in points)
    return (max(lo, 0), max(hi, 0))


def imax(points):
    return (max(p[0] for p in points), max(p[1] for p in points))


def imin(points):
    return (min(p[0] for p in points), min(p[1] for p in points))


def iverdict(span, limit, mode="le"):
    """区间与阈值比较：le = 要求真值 ≤ limit；ge = 要求真值 ≥ limit。区间骑在阈值上判不了。"""
    if span is None:
        return INCONCLUSIVE
    lo, hi = span
    if mode == "le":
        if hi <= limit:
            return PASS
        if lo > limit:
            return FAIL
        return INCONCLUSIVE
    if lo >= limit:
        return PASS
    if hi < limit:
        return FAIL
    return INCONCLUSIVE


def percentile(values, p):
    """最近秩分位数：第 ceil(p%·n) 个有序样本。不插值，结果一定是一个实际样本，便于独立复算。"""
    if not values:
        return None
    ordered = sorted(values)
    n = len(ordered)
    rank = min(max(math.ceil(p / 100 * n), 1), n)
    return ordered[rank - 1]


def percentile_reference(values, p):
    """同一分位数的另一种定义：样本里满足「至少 ceil(p%·n) 个样本 ≤ v」的最小 v。给自检做独立对照。"""
    if not values:
        return None
    needed = min(max(math.ceil(p / 100 * len(values)), 1), len(values))
    for candidate in sorted(values):
        if sum(1 for v in values if v <= candidate) >= needed:
            return candidate
    return None
