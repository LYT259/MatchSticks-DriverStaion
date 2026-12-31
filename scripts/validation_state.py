"""Mac 调度元数据。只查询进程和 Git，不从 Python 启动构建或测试。"""
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import uuid


def query(*args):
    return subprocess.check_output(args, text=True).strip()


def root():
    base = query("git", "rev-parse", "--git-common-dir")
    if not base:
        raise ValueError("找不到共享 Git 目录")
    path = Path(base).resolve() / "matchsticks-validation-v1"
    path.mkdir(mode=0o700, exist_ok=True)
    return path


@contextlib.contextmanager
def locked(path):
    with (path / "mutex").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def write(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as f:
        json.dump(data, f, ensure_ascii=False)
        f.flush()
        os.fsync(f.fileno())
    os.replace(f.name, path)


def read(path):
    return json.loads(path.read_text()) if path.exists() else {}


def identity(pid):
    try:
        return query("/bin/ps", "-p", str(pid), "-o", "lstart=")
    except subprocess.CalledProcessError:
        return ""


def alive(record):
    return bool(record.get("start")) and identity(record["pid"]) == record["start"]


def claim(path, pid, sha, kind, *contract):
    if not re.fullmatch("[0-9a-f]{40}", sha):
        raise ValueError("必须使用完整提交号")
    # 只存摘要。当前目录、会话号、临时目录、等待预算与构建调优参数不影响验证契约（ADR-0035）。
    env = {k: v for k, v in os.environ.items() if k.startswith(
        ("MATCHSTICKS_", "GHDS_", "MDS_", "SWIFT", "CARGO_", "RUST", "SDKROOT"))
        or k in ("DEVELOPER_DIR", "LANG", "LC_ALL", "GH_HOST", "GH_REPO")}
    # 预检已将分支、工作流、等待上限、SSH 目标和实际 Linux 来源写进 contract。
    # 显式填入默认值、仅授权未使用的 fallback、或调节等待/并发/缓存参数均不应另起重复验证。
    for name in ("METRICS_FILE", "WINDOWS_REF", "WINDOWS_WORKFLOW", "WINDOWS_WAIT",
                 "WINDOWS_POLL_SECONDS", "TEST_PORT_WAIT", "LINUX_SSH_HOST",
                 "LINUX_SWIFT_BIN", "LINUX_GITHUB_APPROVED", "LINUX_INCREMENTAL_CACHE",
                 "BUILD_JOBS", "BUILD_NICE", "TEST_JOBS", "CORE_WORKERS",
                 "ISOLATED_WORKERS", "MAC_WAVE_JOBS", "FRESH_BUILD"):
        env.pop("MATCHSTICKS_DS_" + name, None)
    for name in ("CARGO_TARGET_DIR", "CARGO_BUILD_JOBS"):
        env.pop(name, None)
    key = hashlib.sha256(json.dumps([sha, kind, contract, env], sort_keys=True).encode()).hexdigest()
    marker = path / (key + ".active")
    with locked(path):
        prior = read(marker)
        if kind in ("full", "core") and prior:
            old = read(path / prior["id"] / "owner.json")
            if old and "rc" not in old and alive(old):
                print("follow", prior["id"])
                return
        run = uuid.uuid4().hex
        start = identity(pid)
        if not start:
            raise RuntimeError("调用进程已退出")
        (path / run).mkdir(mode=0o700)
        write(path / run / "owner.json", dict(pid=int(pid), start=start, sha=sha,
                                            kind=kind, key=key, created=time.time()))
        write(marker, {"id": run})
        print("lead", run)


def finish(path, run, pid, rc):
    with locked(path):
        owner = path / run / "owner.json"
        info = read(owner)
        if info["pid"] != int(pid) or "rc" in info or not alive(info):
            raise RuntimeError("非本轮持有者")
        info.update(rc=int(rc), finished=time.time())
        write(owner, info)
        marker = path / (info["key"] + ".active")
        if read(marker).get("id") == run:
            marker.unlink()


def status(path, run, sha):
    info = read(path / run / "owner.json")
    if info.get("sha") != sha:
        raise RuntimeError("订阅目标不符")
    if "rc" in info:
        print(info["rc"])
    elif alive(info):
        print("running")
    else:
        raise RuntimeError("原验证中断，无有效结果")


if __name__ == "__main__":
    os.umask(0o077)
    op, *args = sys.argv[1:]
    base = root()
    if op == "root":
        print(base)
    else:
        {"claim": claim, "finish": finish, "status": status}[op](base, *args)
