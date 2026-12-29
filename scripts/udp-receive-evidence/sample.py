#!/usr/bin/env python3
"""#544 真机复测取证采样器（只读；macOS）。

每 interval 秒采一组快照，写成 samples.jsonl（逐行 JSON）和 samples.log（人读，带相邻两次的增量）。
采的都是判定「网卡收到了、DS 却零接收」时需要对照的东西：

  - UDP 1110 / 1150 的持有者：lsof（进程、PID、本地地址）与 netstat -anv（接收队列、rxbytes）
  - 内核计数：netstat -s -p udp（delivered / dropped due to no socket / full socket buffers）、
    netstat -s -p ip（dropped due to NECP policy / no route）
  - 指定网卡：ifconfig（地址、status）与 netstat -I -d -b（收发包、错误、丢弃）
  - 本机 MatchSticks 进程清单（内置模拟器子进程是否还活着）
  - DS 日志的新增行（UDP 接收诊断 / 接收恢复 / link established / communication lost / 直连路由）

用法：
  python3 -I scripts/udp-receive-evidence/sample.py --nic en9 --out <目录> \
      [--interval 2] [--duration 180] [--log <ds.log>] [--tcpdump]

--tcpdump 需要 sudo 已缓存凭据（脚本不弹密码）；起不来说明原因并继续采样。抓包进程只按记下的 PID 收尾。
"""
import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time

LOG_PATTERNS = re.compile(
    r"UDP 接收诊断|UDP 接收恢复|UDP receive diagnostics|UDP receive recovered|"
    r"link established|communication lost|UDP robot direct route|No robot interface matched|"
    r"UDP 机器人直连|UDP 未匹配|UDP bind .* failed|Simulator started|模拟器已启动|connection target changed")
UDP_KEYS = {
    "datagrams_received": re.compile(r"^\s*(\d+) datagrams received"),
    "delivered": re.compile(r"^\s*(\d+) delivered"),
    "dropped_no_socket": re.compile(r"^\s*(\d+) dropped due to no socket"),
    "dropped_full_socket": re.compile(r"^\s*(\d+) dropped due to full socket buffers"),
    "bad_checksum": re.compile(r"^\s*(\d+) with bad checksum"),
    "not_hashed_pcb": re.compile(r"^\s*(\d+) not for hashed pcb"),
    "datagrams_output": re.compile(r"^\s*(\d+) datagrams output"),
}
IP_KEYS = {
    "necp_policy_dropped": re.compile(r"(\d+) packet[s]? dropped due to NECP policy"),
    "output_no_route": re.compile(r"(\d+) output packets? discarded due to no route"),
    "bad_header_checksum": re.compile(r"(\d+) bad header checksums"),
}


def run(cmd, timeout=10):
    """跑一条命令，返回 (退出码, 合并后的输出)；超时或不存在返回 (-1, '')。不抛异常。"""
    try:
        proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              timeout=timeout, env=dict(os.environ, LC_ALL="C"))
        return proc.returncode, proc.stdout.decode("utf-8", "replace")
    except (OSError, subprocess.TimeoutExpired) as error:
        return -1, "<<%s: %s>>" % (" ".join(cmd), error)


def parse_counters(text, table):
    found = {}
    for line in text.splitlines():
        for name, pattern in table.items():
            if name not in found:
                match = pattern.match(line) if pattern.pattern.startswith("^") else pattern.search(line)
                if match:
                    found[name] = int(match.group(1))
    return found


def udp_holders():
    code, lsof = run(["lsof", "-nP", "-iUDP:1150", "-iUDP:1110"])
    holders = []
    for line in lsof.splitlines()[1:]:
        parts = line.split()
        if len(parts) >= 9:
            holders.append({"tool": "lsof", "command": parts[0], "pid": parts[1], "local": parts[8]})
    _, netstat = run(["netstat", "-anv", "-p", "udp"])
    for line in netstat.splitlines():
        parts = line.split()
        # udp4/udp6  Recv-Q Send-Q Local Foreign (state) rxbytes txbytes rhiwat shiwat process:pid ...
        if len(parts) >= 12 and (parts[0].startswith("udp")) and re.search(r":(1150|1110)$", parts[3]):
            holders.append({"tool": "netstat", "recvq": parts[1], "local": parts[3],
                            "rxbytes": parts[6], "txbytes": parts[7], "process": parts[11]})
    return holders, lsof


def nic_snapshot(nic):
    _, ifconfig = run(["ifconfig", nic])
    summary = {
        "inet": re.findall(r"inet (\S+)", ifconfig),
        "status": (re.findall(r"status: (\S+)", ifconfig) or [""])[0],
        "flags": (re.findall(r"flags=\S*<([^>]*)>", ifconfig) or [""])[0],
    }
    _, counters = run(["netstat", "-I", nic, "-d", "-b"])
    # 按表头列名取值（各版本 macOS 的列顺序不同；非 Link 行的差错列是 "-"）。Drop 列是入站丢弃。
    lines = counters.splitlines()
    header = lines[0].split() if lines else []
    link_row = next((line.split() for line in lines[1:] if "<Link#" in line and line.split()[0:1] == [nic]), None)
    if link_row and len(link_row) == len(header):
        row = dict(zip(header, link_row))
        def number(name):
            try:
                return int(row.get(name, ""))
            except ValueError:
                return 0
        summary.update({"ipkts": number("Ipkts"), "ierrs": number("Ierrs"), "idrops": number("Drop"),
                        "opkts": number("Opkts"), "oerrs": number("Oerrs")})
    return summary


def ds_processes():
    """DS 与内置模拟器进程（按进程名匹配；不带 -f，免得把路径里带项目名的编译进程也算进来）。"""
    _, output = run(["pgrep", "-l", r"MatchSticksDriverStaion(Sim)?$"])
    return [line.strip() for line in output.splitlines() if line.strip()]


class LogFollower:
    """只读 DS 日志的新增行（按字节偏移，不整文件重读）。"""

    def __init__(self, path):
        self.path = path
        self.offset = os.path.getsize(path) if path and os.path.exists(path) else 0

    def new_lines(self):
        if not self.path or not os.path.exists(self.path):
            return []
        size = os.path.getsize(self.path)
        if size < self.offset:
            self.offset = 0  # 被轮转或重建
        with open(self.path, "rb") as handle:
            handle.seek(self.offset)
            data = handle.read()
        self.offset += len(data)
        text = data.decode("utf-8", "replace")
        return [line for line in text.splitlines() if LOG_PATTERNS.search(line)]


def fmt_counters(current, previous):
    def delta(key):
        if key not in current or previous is None or key not in previous:
            return str(current.get(key, "?"))
        return "%d(+%d)" % (current[key], current[key] - previous[key])
    return " ".join("%s=%s" % (key, delta(key)) for key in current)


def start_tcpdump(nic, out_dir):
    if shutil.which("tcpdump") is None:
        print("sample.py: 没有 tcpdump，跳过抓包", file=sys.stderr)
        return None
    if run(["sudo", "-n", "true"])[0] != 0:
        print("sample.py: sudo 没有缓存凭据，跳过抓包；需要抓包请先 sudo -v 再带 --tcpdump 重跑", file=sys.stderr)
        return None
    pcap = os.path.join(out_dir, "%s.pcap" % nic)
    # 比 12-25 的过滤器多加 icmp：DS 侧没有套接字时内核会回 ICMP port-unreachable，这是判据之一
    capture_filter = "udp port 1110 or udp port 1150 or icmp or arp or port 1740"
    log = open(os.path.join(out_dir, "tcpdump.log"), "ab")
    proc = subprocess.Popen(["sudo", "-n", "tcpdump", "-i", nic, "-n", "-s", "0", "-w", pcap, capture_filter],
                            stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
    time.sleep(1.0)
    if proc.poll() is not None:
        print("sample.py: tcpdump 起不来（退出码 %s），见 tcpdump.log" % proc.returncode, file=sys.stderr)
        return None
    with open(os.path.join(out_dir, "tcpdump.pid"), "w") as handle:
        handle.write("%d\n" % proc.pid)
    print("sample.py: tcpdump 已启动 pid=%d → %s（过滤器：%s）" % (proc.pid, pcap, capture_filter))
    return proc


def stop_tcpdump(proc):
    if proc is None:
        return
    # 只按自己记下的 PID 收尾；sudo 包着的 tcpdump 收到 INT 即落盘退出
    try:
        os.kill(proc.pid, signal.SIGINT)
        proc.wait(timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        print("sample.py: tcpdump 未在 10 秒内退出，请手动检查 pid=%d" % proc.pid, file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(description="#544 真机复测取证采样器（只读）")
    parser.add_argument("--nic", required=True, help="连机器人 / Radio 的有线网卡，例如 en9")
    parser.add_argument("--out", required=True, help="输出目录")
    parser.add_argument("--interval", type=float, default=2.0)
    parser.add_argument("--duration", type=float, default=180.0)
    parser.add_argument("--log", default=None, help="DS 的 LOG_FILE（只读新增行）")
    parser.add_argument("--tcpdump", action="store_true", help="同时起 tcpdump（需要 sudo 已缓存凭据）")
    args = parser.parse_args()

    os.makedirs(args.out, exist_ok=True)
    jsonl_path = os.path.join(args.out, "samples.jsonl")
    text_path = os.path.join(args.out, "samples.log")
    follower = LogFollower(args.log)
    capture = start_tcpdump(args.nic, args.out) if args.tcpdump else None

    deadline = time.time() + args.duration
    previous = None
    samples = 0
    with open(jsonl_path, "w") as jsonl, open(text_path, "w") as text:
        try:
            while True:
                now = time.time()
                holders, lsof_raw = udp_holders()
                _, udp_text = run(["netstat", "-s", "-p", "udp"])
                _, ip_text = run(["netstat", "-s", "-p", "ip"])
                sample = {
                    "epoch": now,
                    "iso": time.strftime("%Y-%m-%dT%H:%M:%S", time.localtime(now)) + (".%03d" % (int(now * 1000) % 1000)),
                    "holders": holders,
                    "lsof_raw": lsof_raw,
                    "udp": parse_counters(udp_text, UDP_KEYS),
                    "ip": parse_counters(ip_text, IP_KEYS),
                    "nic": nic_snapshot(args.nic),
                    "processes": ds_processes(),
                    "log": follower.new_lines(),
                }
                samples += 1
                jsonl.write(json.dumps(sample, ensure_ascii=False) + "\n")
                text.write("=== sample %d  %s\n" % (samples, sample["iso"]))
                text.write("  holders(1150/1110): %s\n" % (", ".join(
                    "%s:%s %s" % (h.get("command", h.get("process", "?")), h.get("pid", ""), h["local"]) for h in holders)
                    or "无"))
                text.write("  udp: %s\n" % fmt_counters(sample["udp"], previous["udp"] if previous else None))
                text.write("  ip:  %s\n" % fmt_counters(sample["ip"], previous["ip"] if previous else None))
                def nic_delta(key):
                    current_value = sample["nic"].get(key, 0)
                    previous_value = previous["nic"].get(key, 0) if previous else 0
                    return "%d" % current_value if previous is None else "%d(+%d)" % (current_value, current_value - previous_value)
                text.write("  nic: %s %s inet=%s ipkts=%s ierrs=%s idrops=%s opkts=%s oerrs=%s\n" % (
                    args.nic, sample["nic"]["status"], ",".join(sample["nic"]["inet"]),
                    nic_delta("ipkts"), sample["nic"].get("ierrs", "?"), sample["nic"].get("idrops", "?"),
                    nic_delta("opkts"), sample["nic"].get("oerrs", "?")))
                text.write("  processes: %s\n" % ("; ".join(sample["processes"]) or "无"))
                for line in sample["log"]:
                    text.write("  log: %s\n" % line)
                text.flush()
                jsonl.flush()
                previous = sample
                if time.time() >= deadline:
                    break
                time.sleep(max(0.0, min(args.interval, deadline - time.time())))
        except KeyboardInterrupt:
            text.write("=== interrupted by user\n")
        finally:
            stop_tcpdump(capture)
    print("sample.py: %d 个样本 → %s" % (samples, text_path))
    return 0


if __name__ == "__main__":
    sys.exit(main())
