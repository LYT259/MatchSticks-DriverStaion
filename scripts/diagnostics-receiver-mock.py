#!/usr/bin/env python3
"""打包版 E2E 用的诊断记录接收端（本机回环，替代 Cloudflare Worker；ADR-0011）。

用法：diagnostics-receiver-mock.py --port <端口> --out <目录>

只收 POST /v1/sessions。按与正式接收端相同的约定校验请求体：
4 字节大端清单长度 + 清单 JSON + 记录文件的 gzip。gzip 用标准库解压，
头、CRC-32、长度有一处不对都会算失败。每收一份写 <目录>/NNN.bin 与 summary.json；
全部合法回 200 {"accepted":true}，否则回 400 并把原因记进 summary.json。
拿到第一份合法上传后自动退出（E2E 只需要一份）。
"""
import argparse
import gzip
import json
import struct
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

MAX_UPLOAD = 4 * 1024 * 1024
END_REASONS = {"operatorDisable", "practiceDisable", "autoDisable", "watchdog", "estop", "appQuit", "uncleanExit"}


class Handler(BaseHTTPRequestHandler):
    out: Path = Path(".")
    accepted = 0
    rejected = 0
    errors: list = []

    def log_message(self, fmt, *args):  # 安静：结果都写进 summary.json
        return

    def do_POST(self):
        if self.path != "/v1/sessions":
            self.reply(404, {"error": "not found"})
            return
        length = int(self.headers.get("content-length") or 0)
        if length > MAX_UPLOAD:
            self.reject("上传体超过 4 MB")
            return
        body = self.rfile.read(length)
        problem = self.validate(body)
        if problem:
            self.reject(problem)
            return
        self.accepted += 1
        (self.out / f"{self.accepted:03d}.bin").write_bytes(body)
        self.summary()
        self.reply(200, {"accepted": True})
        # E2E 只需要一份：应答写完后退出，避免留一个常驻进程
        import threading
        threading.Thread(target=self.server.shutdown, daemon=True).start()

    def validate(self, body):
        if len(body) < 4 + 2 + 20:
            return "上传体过短"
        (manifest_length,) = struct.unpack(">I", body[:4])
        if manifest_length < 2 or manifest_length > 65536 or 4 + manifest_length + 20 > len(body):
            return f"清单长度不合法：{manifest_length}"
        try:
            manifest = json.loads(body[4:4 + manifest_length].decode("utf-8"))
            session = gzip.decompress(body[4 + manifest_length:]).decode("utf-8")
        except Exception as error:  # noqa: BLE001 —— 任何解析失败都算坏包
            return f"清单或 gzip 解析失败：{error}"
        begin, end = manifest.get("begin") or {}, manifest.get("end") or {}
        if manifest.get("format") != 1 or not isinstance(manifest.get("id"), str):
            return "清单缺少 format / id"
        if not isinstance(begin.get("team"), int) or begin.get("protocol") not in ("ni", "mrc"):
            return "begin.team / begin.protocol 不合法"
        if end.get("reason") not in END_REASONS:
            return f"end.reason 不在已知取值内：{end.get('reason')}"
        if begin.get("id") != manifest.get("id"):
            return "清单 id 与 begin.id 不一致"
        lines = [line for line in session.split("\n") if line.strip()]
        if not lines or not lines[0].startswith('{"type":"begin"') or not lines[-1].startswith('{"type":"end"'):
            return "记录文件首行不是 begin 或末行不是 end"
        self.last = {"id": manifest["id"], "team": begin["team"], "reason": end.get("reason"), "lines": len(lines)}
        return None

    last = {}

    def reject(self, reason):
        self.rejected += 1
        self.errors.append(reason)
        self.summary()
        self.reply(400, {"error": reason})

    def summary(self):
        payload = {"accepted": self.accepted, "rejected": self.rejected, "errors": self.errors, "last": self.last}
        (self.out / "summary.json").write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")

    def reply(self, status, payload):
        data = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--out", required=True)
    args = parser.parse_args()
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    Handler.out = out
    server = HTTPServer(("127.0.0.1", args.port), Handler)
    print(f"listening on 127.0.0.1:{args.port}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    sys.exit(main())
