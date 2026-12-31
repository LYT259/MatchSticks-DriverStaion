"""按 beta 第一父链计算整批风险，计数和截止时间由各工作树共享。"""
import json
from pathlib import Path
import re
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from validation_state import alive, identity, locked, query, read, root, write

LIMIT = 5
WINDOW = 4 * 3600
# 仅允许明确的展示层文件延后。原生控制、协议、构建、权限和未知目录默认全量。
PAGES = re.compile(r"app/web/src/pages/(Mac|Camera|Messages|Robot)Page\.tsx")
STYLES = re.compile(r"app/web/src/pages/(Mac|Camera|Messages|Robot)\.css")
SENSITIVE = re.compile(
    r"enable|disable|stop|watchdog|safety|heartbeat|interlock|disconnect|emergency|"
    r"global.?key|permission|protocol|socket|network|invoke|core_|ffi|command|"
    r"急停|使能|失能|断开|断联|看门狗|安全|通信|控制包|权限", re.I)


def category(path):
    if path.endswith(".md") or path in (".gitignore", "scripts/test-docs.sh"):
        return "docs"
    if path.startswith("Tests/DSCoreTests/") and path.endswith(".swift"):
        return "core"
    if (path.startswith("scripts/room-p7/") and path.endswith(".py")) or path == "scripts/test-room-p7.sh":
        return "offline"
    if STYLES.fullmatch(path):
        return "style"
    if PAGES.fullmatch(path):
        return "ordinary"
    return "full"


def classify(commit):
    """每次合入单独检查，保留被后续回滚的变更。-z 避免文件名歧义。"""
    args = ["git", "diff", "--no-ext-diff", "--no-textconv", "--no-renames"]
    pair = [commit + "^1", commit]
    raw = subprocess.check_output(args + ["--raw", "-z"] + pair).split(b"\0")
    if not raw[-1] == b"" or len(raw) % 2 != 1:
        return "full"
    kinds = set()
    for i in range(0, len(raw)-1, 2):
        old, new, _, _, status = raw[i].split()
        if status not in (b"A", b"M") or new not in (b"100644", b"100755"):
            return "full"
        if status == b"M" and old != b":" + new:
            return "full"
        kinds.add(category(raw[i+1].decode(errors="replace")))
    if kinds == {"docs", "offline"}:
        return "offline-docs"
    if len(kinds) != 1:
        return "full"
    mode = kinds.pop()
    if mode in ("style", "ordinary"):
        patch = query(*(args + ["-U0"] + pair))
        if "Binary files" in patch or SENSITIVE.search(patch):
            return "full"
    return mode


def plan(entries, now, flush=False):
    """entries 中包括已做专项但仍未全量验收的普通提交。"""
    ordinary = [ts for mode, ts, done in entries if mode == "ordinary"]
    todo = {mode for mode, ts, done in entries if not done}
    due = min(ordinary) + WINDOW if ordinary else 0
    if (flush or "full" in todo or len(ordinary) >= LIMIT or
            (ordinary and now >= due) or len(todo) > 1):
        action = "full"
    else:
        action = next(iter(todo), "idle")
    return action, len(ordinary), due


def decide(state, head, now, flush):
    base = state.get("base")
    if flush or not base or state.get("require_full"):
        return "full", 0, 0
    # 历史重写、浅克隆、遗漏过多时不作豁免。
    history = query("git", "log", "--first-parent", "-101", "--format=%H %ct", head).splitlines()
    entries = []
    cursor = state.get("checked")
    done = False
    for line in history:
        sha, timestamp = line.split()
        if sha == base:
            return plan(entries, now)
        done |= sha == cursor
        mode = classify(sha)
        ts = int(timestamp)
        if ts > now + 60:
            return "full", 0, 0
        entries.append((mode, ts, done))
    return "full", 0, 0


def main():
    op, *args = sys.argv[1:]
    path = root()
    db = path / "beta.json"
    with locked(path):
        state = read(db)
        if op == "status":
            print(json.dumps(state, ensure_ascii=False, indent=2))
            return
        if op == "watch":
            pid = int(args[0])
            if not state.get("due") or state.get("blocked"):
                return
            prev = state.get("timer")
            if prev and prev["pid"] != pid and alive(prev):
                return
            state["timer"] = dict(pid=pid, start=identity(pid))
            write(db, state)
            remaining = state["due"] - int(time.time())
            if remaining > 0:
                print(min(60, remaining))
            else:
                print(state["head"] + "\t" + state["checkout"])
            return
        if op == "detach":
            pid = int(args[0])
            cur = state.get("runner")
            if cur and cur.get("pid") == pid:
                state.pop("runner", None)
                write(db, state)
            return
        head = args[0]
        if not re.fullmatch("[a-f0-9]{40}", head):
            raise ValueError("无效的 beta 提交")
        if op == "attach":
            pid = int(args[1])
            start = identity(pid)
            if not start:
                raise RuntimeError("调用进程已退出")
            prev = state.get("runner")
            supersede = ""
            if prev and prev.get("pid") != pid and alive(prev):
                prev_head = prev.get("head", "")
                if prev_head and prev_head != head and subprocess.run(
                        ["git", "merge-base", "--is-ancestor", prev_head, head]).returncode == 0:
                    supersede = f"{prev['pid']}\t{prev_head}\t{prev['start']}"
            # 同一提交已有活跃执行者时保留原登记，由 validate-all.sh 订阅共享结果，不覆盖也不抢占。
            if not (prev and prev.get("head") == head and alive(prev)):
                state["runner"] = dict(pid=pid, start=start, head=head)
                write(db, state)
            if supersede:
                print(supersede)
            return
        if op == "begin":
            now = int(time.time())
            old = state.get("head")
            if old and old != head and subprocess.run(
                    ["git", "merge-base", "--is-ancestor", head, old]).returncode == 0:
                raise RuntimeError("已有更新的待验提交，拒绝倒退")
            action, count, due = decide(state, head, now, args[1] == "--flush")
            if args[1] == "--timer" and (old != head or state.get("blocked") or not due or due > now):
                print("obsolete")
                return
            state.update(head=head, checkout=str(Path.cwd()), count=count, due=due,
                         action=action, blocked=action == "full", require_full=action == "full")
            write(db, state)
            print(action)
        elif op == "end":
            action, remote = args[1:]
            runner = state.get("runner")
            if state.get("head") != head:
                raise RuntimeError("已有更新的登记，保留待验批次")
            if action == "full":
                state = dict(base=head, checked=head, head=head, due=0, count=0)
            elif state.get("action") != action:
                raise RuntimeError("验收计划已变化，不能推进专项记录")
            else:
                state["checked"] = head
            if runner and runner.get("head") != head and alive(runner):
                state["runner"] = runner
            if remote != head:
                state.update(next_head=remote, blocked=True)
                write(db, state)
                raise RuntimeError("beta 已前进，另行登记新提交 " + remote)
            state.pop("next_head", None)
            write(db, state)
            print(state.get("due", 0))
        else:
            raise ValueError("未知操作")


if __name__ == "__main__":
    main()
