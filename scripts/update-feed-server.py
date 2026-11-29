#!/usr/bin/env python3
"""Sparkle 升级链路 E2E 的本地升级源（scripts/test-update.sh 调用）。

启动即按候选端口顺序绑定：绑定成功才算选定，选中的端口写入 port-file 后才开始服务。
从选定到整个升级链结束，端口都由本进程占着；并行会话的升级源只会顺延到下一个候选，
不会出现双方都查到同一端口空闲、后绑定的一方以 Errno 48 失败的情况。

退出码：0 正常结束；2 参数错误；3 候选端口全部不可用（此时不写 port-file）。
"""
import argparse
import functools
import http.server
import os
import sys
import threading


class LoggingHandler(http.server.SimpleHTTPRequestHandler):
    request_log = None
    log_lock = threading.Lock()

    def log_request_headers(self):
        with self.log_lock, open(self.request_log, "a", encoding="utf-8") as stream:
            stream.write(f"{self.command} {self.path} {self.request_version}\n")
            stream.write(str(self.headers))
            stream.write("\n")

    def do_GET(self):
        self.log_request_headers()
        super().do_GET()

    def do_HEAD(self):
        self.log_request_headers()
        super().do_HEAD()


def parse_candidates(text):
    ports = []
    for item in text.split(","):
        item = item.strip()
        if not item:
            continue
        try:
            port = int(item)
        except ValueError:
            raise ValueError(f"候选端口不是整数：{item}") from None
        if not 0 < port < 65536:
            raise ValueError(f"候选端口超出范围：{item}")
        ports.append(port)
    if not ports:
        raise ValueError("没有给出任何候选端口")
    return ports


def bind_first_available(ports, handler):
    for port in ports:
        try:
            return port, http.server.ThreadingHTTPServer(("127.0.0.1", port), handler)
        except OSError as error:
            print(f"候选端口 {port} 不可用，顺延下一个：{error}", file=sys.stderr)
    return None, None


def write_port_file(path, port):
    temporary = f"{path}.tmp"
    with open(temporary, "w", encoding="utf-8") as stream:
        stream.write(f"{port}\n")
    os.replace(temporary, path)


def main():
    parser = argparse.ArgumentParser(description="本地升级源：启动即绑定候选端口。")
    parser.add_argument("--candidates", required=True, help="逗号分隔的候选端口，按顺序尝试绑定")
    parser.add_argument("--port-file", required=True, help="绑定成功后写入选中端口的文件")
    parser.add_argument("--web", required=True, help="对外提供的目录（appcast 与 zip）")
    parser.add_argument("--requests", required=True, help="记录每个请求头的日志文件")
    args = parser.parse_args()
    try:
        ports = parse_candidates(args.candidates)
    except ValueError as error:
        print(f"candidates：{error}", file=sys.stderr)
        return 2
    LoggingHandler.request_log = args.requests
    handler = functools.partial(LoggingHandler, directory=args.web)
    port, server = bind_first_available(ports, handler)
    if server is None:
        print(f"候选端口全部不可用：{args.candidates}", file=sys.stderr)
        return 3
    write_port_file(args.port_file, port)
    print(f"本地升级源已绑定 127.0.0.1:{port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
