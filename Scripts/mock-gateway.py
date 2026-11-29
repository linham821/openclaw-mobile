#!/usr/bin/env python3
"""本地 OpenClaw 网关桩：用于 CI/模拟器上的端到端试运行。

复刻 App 依赖的三个接口，返回与真实网关一致的响应格式：
  GET  /health
  GET  /v1/models
  POST /v1/chat/completions  (stream=true → SSE)

用法：python3 Scripts/mock-gateway.py [port]
"""

import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 18789
REPLY = "来自 Mac 的流式回复：连接、认证与 SSE 渲染均已打通。"


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        sys.stderr.write("[mock-gateway] %s\n" % (fmt % args))

    def _json(self, payload, status=200):
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _authorized(self):
        return self.headers.get("Authorization", "") == "Bearer demo-token"

    def do_GET(self):
        if self.path.startswith("/health"):
            self._json({"ok": True, "status": "live"})
        elif self.path.startswith("/v1/models"):
            if not self._authorized():
                self._json({"error": {"message": "Unauthorized", "type": "unauthorized"}}, status=401)
                return
            self._json({"data": [{"id": "openclaw/coordinator"}]})
        else:
            self._json({"error": {"message": "not found"}}, status=404)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length) if length else b"{}"
        try:
            request = json.loads(raw or b"{}")
        except json.JSONDecodeError:
            request = {}

        if not self.path.startswith("/v1/chat/completions"):
            self._json({"error": {"message": "not found"}}, status=404)
            return

        if not self._authorized():
            self._json({"error": {"message": "Unauthorized", "type": "unauthorized"}}, status=401)
            return

        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Transfer-Encoding", "chunked")
        self.send_header("Connection", "close")
        self.end_headers()

        def write_chunk(payload: bytes):
            # HTTP/1.1 分块传输：真实服务器（含 OpenClaw 网关）也走 chunked，
            # 用关闭连接定界的响应会让 URLSession 读不到流式内容
            self.wfile.write(f"{len(payload):X}\r\n".encode() + payload + b"\r\n")
            self.wfile.flush()

        model = request.get("model", "openclaw/coordinator")
        chunks = [REPLY[i:i + 6] for i in range(0, len(REPLY), 6)]
        for index, piece in enumerate(chunks):
            payload = {
                "id": "chatcmpl-demo",
                "object": "chat.completion.chunk",
                "model": model,
                "choices": [
                    {
                        "index": 0,
                        "delta": {"content": piece},
                        "finish_reason": "stop" if index == len(chunks) - 1 else None,
                    }
                ],
            }
            body = f"data: {json.dumps(payload, ensure_ascii=False)}\n\n".encode()
            write_chunk(body)
            time.sleep(0.05)
        write_chunk(b"data: [DONE]\n\n")
        self.wfile.write(b"0\r\n\r\n")
        self.wfile.flush()


if __name__ == "__main__":
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    print(f"[mock-gateway] listening on http://127.0.0.1:{PORT}", flush=True)
    server.serve_forever()