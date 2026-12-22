#!/usr/bin/env python3
"""本地模拟统计服务端（仅用于测试；不连公网、不写入真实数据目录）。

用法：python3 tests/mock_usage_server.py --log /tmp/xxx/requests.jsonl
启动后向 stdout 打印 PORT=<端口>。上报地址形如 http://127.0.0.1:<端口>/<scenario>/usage.php（可带 __后缀 让同名场景各用例独立计数，如 accept__life），
其中基础名 <scenario>（__ 之前）决定服务端行为：
  accept    正常 v2：逐事件 accepted
  slow      延迟 0.5s 后 accepted（用于验证先入队再发、关闭时取消）
  receipts  action → duplicate；active_start → rejected(reason=bad_field)；其余 accepted
  partial   批量 ≥2 个事件时只回第一个事件的回执（其余省略），单事件全部 accepted
  failtwice 前两次 500，之后 accepted
  rate429   第一次 429 + Retry-After: 1，之后 accepted
  legacy    旧 v1 服务端：schema=2 请求返回 v1 响应（无 supported_events / results，accepted=0）；
            schema=1 请求正常接受（received/accepted/stored = 事件数）
  notfound  404
  hang      挂起 3 秒后 accepted（验证退出不长时间阻塞）
每次请求追加一行 JSON：{ts, scenario, path, raw, body, attempt}。
"""
import argparse
import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOCK = threading.Lock()
ATTEMPTS = {}
LOG_PATH = None


def log_request(entry):
    with LOCK:
        with open(LOG_PATH, "a", encoding="utf-8") as f:
            f.write(json.dumps(entry, ensure_ascii=False) + "\n")


def results_for(body, override=None):
    out = []
    for i, ev in enumerate(body.get("events", [])):
        if override:
            out.append(override(i, ev))
        else:
            out.append({"eid": ev.get("eid"), "status": "accepted"})
    return out


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # 静默
        pass

    def _send(self, status, obj, headers=None):
        data = json.dumps(obj).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0") or "0")
        raw_bytes = self.rfile.read(length) if length else b""
        raw = raw_bytes.decode("utf-8", "replace")
        try:
            body = json.loads(raw)
        except Exception:
            body = None
        parts = [p for p in self.path.split("?")[0].split("/") if p]
        full = parts[0] if parts else "accept"
        scenario = full.split("__")[0]
        with LOCK:
            ATTEMPTS[full] = ATTEMPTS.get(full, 0) + 1
            attempt = ATTEMPTS[full]
        log_request({"ts": time.time(), "scenario": full, "path": self.path,
                     "raw": raw, "body": body, "attempt": attempt})
        if not isinstance(body, dict):
            self._send(400, {"ok": False, "error": "bad_json"})
            return
        events = body.get("events") or []
        n = len(events)
        base = {"ok": True, "schema": 2, "server_time": int(time.time()), "metric_version": "usage-v2",
                "supported_events": ["launch", "active_start", "heartbeat", "active_end", "exit", "action"],
                "received": n}

        def v2(results, accepted=None, duplicates=0, rejected=0):
            acc = accepted if accepted is not None else sum(1 for r in results if r["status"] == "accepted")
            dup = duplicates or sum(1 for r in results if r["status"] == "duplicate")
            rej = rejected or sum(1 for r in results if r["status"] == "rejected")
            obj = dict(base)
            obj.update({"accepted": acc, "duplicates": dup, "rejected": rej, "stored": acc, "results": results})
            return obj

        if scenario == "accept":
            self._send(200, v2(results_for(body)))
        elif scenario == "slow":
            time.sleep(0.5)
            self._send(200, v2(results_for(body)))
        elif scenario == "hang":
            time.sleep(3.0)
            try:
                self._send(200, v2(results_for(body)))
            except Exception:
                pass
        elif scenario == "receipts":
            def ov(i, ev):
                if ev.get("type") == "action":
                    return {"eid": ev.get("eid"), "status": "duplicate"}
                if ev.get("type") == "active_start":
                    return {"eid": ev.get("eid"), "status": "rejected", "reason": "bad_field"}
                return {"eid": ev.get("eid"), "status": "accepted"}
            rs = results_for(body, ov)
            self._send(200, v2(rs, accepted=None, duplicates=1, rejected=1) if any(r["status"] == "duplicate" for r in rs) or any(r["status"] == "rejected" for r in rs) else v2(rs))
        elif scenario == "partial":
            if attempt == 1:
                time.sleep(0.3)
            if n >= 2:
                rs = [{"eid": events[0].get("eid"), "status": "accepted"}]
                self._send(200, v2(rs, accepted=1, duplicates=0, rejected=0))
            else:
                self._send(200, v2(results_for(body)))
        elif scenario == "failtwice":
            if attempt <= 2:
                self._send(500, {"ok": False, "error": "temporary"})
            else:
                self._send(200, v2(results_for(body)))
        elif scenario == "rate429":
            if attempt <= 1:
                self._send(429, {"ok": False, "error": "rate_limited"}, {"Retry-After": "1"})
            else:
                self._send(200, v2(results_for(body)))
        elif scenario == "legacy":
            if body.get("schema") == 2:
                self._send(200, {"ok": True, "received": n, "accepted": 0, "duplicates": 0, "stored": 0})
            else:
                self._send(200, {"ok": True, "received": n, "accepted": n, "duplicates": 0, "stored": n})
        elif scenario == "notfound":
            self._send(404, {"ok": False, "error": "not_found"})
        else:
            self._send(200, v2(results_for(body)))


def main():
    global LOG_PATH
    ap = argparse.ArgumentParser()
    ap.add_argument("--log", required=True)
    args = ap.parse_args()
    LOG_PATH = args.log
    open(LOG_PATH, "w", encoding="utf-8").close()
    srv = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    srv.daemon_threads = True
    print("PORT=%d" % srv.server_address[1], flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
