"""Badly behaving local server for the host safety tests. No external API calls.

Usage: run_host_safety_server.py <command...>   ({url} in the command is replaced)
"""
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BODIES = {
    "ok": b'{"items": [1, 2, 3], "password": "secret"}',
    "empty": b"",
    "garbage": bytes(range(256)) * 20,
    "cut-json": b'{"items": [1, 2, {"name": "ab',
    "html": b"<html><body>502 Bad Gateway</body></html>",
    "null": b"null",
    "huge-number": b'{"value": 1e999, "other": -1e999}',
    "deep": b"[" * 500 + b"]" * 500,
    "too-deep": b"[" * 100_000 + b"]" * 100_000,
    "same-keys": '{"\u00e9": 1, "e\u0301": 2, "a": 1, "a": 2}'.encode(),
    "big": b'{"text": "' + b"x" * 3_000_000 + b'"}',
}
STATUSES = {"error500": 500, "error401": 401, "error429": 429}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        self.reply()

    def do_POST(self):
        self.reply()

    def reply(self):
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        kind = self.path.strip("/").split("/")[0].split("?")[0]
        if kind == "hang-up":  # Closes the connection without any answer.
            self.close_connection = True
            return
        if kind == "cut-off":  # Promises more bytes than it sends.
            self.send_response(200)
            self.send_header("Content-Length", "1000")
            self.end_headers()
            self.wfile.write(b"only this")
            self.close_connection = True
            return
        if kind == "slow":
            time.sleep(0.05)
        body = BODIES.get(kind, BODIES["ok"])
        self.send_response(STATUSES.get(kind, 200))
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass

    def handle(self):
        try:
            super().handle()
        except OSError:
            pass  # The app cancelled the request.


class Server(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 512


with Server(("127.0.0.1", 0), Handler) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{server.server_port}"
    code = subprocess.run([part.replace("{url}", url) for part in sys.argv[1:]]).returncode
    server.shutdown()
    sys.exit(1 if code else 0)
