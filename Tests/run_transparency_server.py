"""Local HTTP and HTTPS server for the transparency tests. No external API calls.

Usage: run_transparency_server.py <certificate> <key> <command...>
{http} and {https} in the command are replaced by the servers' addresses.
"""
import hashlib
import json
import ssl
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

LOGIN = "Basic dTpw"  # u:p
lock = threading.Lock()
hits = {}
connections = 0


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def setup(self):
        global connections
        with lock:
            connections += 1
        super().setup()

    def do_GET(self):
        self.reply(b"")

    def do_POST(self):
        if self.headers.get("Content-Length"):
            self.reply(self.rfile.read(int(self.headers["Content-Length"])))
        else:
            self.reply(self.read_chunks())

    def read_chunks(self):
        body = b""
        while size := int(self.rfile.readline().strip() or b"0", 16):
            body += self.rfile.read(size)
            self.rfile.readline()
        self.rfile.readline()
        return body

    def send(self, status, content, headers=None):
        data = json.dumps(content).encode()
        self.send_response(status)
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def reply(self, body):
        url = urlparse(self.path)
        query = parse_qs(url.query)
        with lock:
            hits[self.path] = hits.get(self.path, 0) + 1
        echo = {
            "method": self.command,
            "md5": hashlib.md5(body).hexdigest(),
            "cookie": self.headers.get("Cookie"),
            "app": self.headers.get("X-App"),
            "sdk": self.headers.get("X-APIObservability-Session"),
        }
        echo = {name: value for name, value in echo.items() if value is not None}
        if url.path == "/set-cookie":
            self.send(200, {}, {"Set-Cookie": f"{query['name'][0]}=1; Path=/; Max-Age=999"})
        elif url.path == "/basic" and self.headers.get("Authorization") != LOGIN:
            self.send(401, {}, {"WWW-Authenticate": f'Basic realm="{url.query}"'})
        elif url.path.startswith("/redirect"):
            self.send(int(url.path[-3:]), {}, {"Location": "/echo"})
        elif url.path.startswith("/cached/"):
            control = url.path.split("/")[2]
            self.send(200, {}, {} if control == "none" else {"Cache-Control": control})
        elif url.path == "/slow":
            time.sleep(3)
            self.send(200, {})
        elif url.path == "/hits":
            self.send(200, {"count": hits.get(url.query.removeprefix("path="), 0)}, {"Cache-Control": "no-store"})
        elif url.path == "/connections":
            self.send(200, {"count": connections}, {"Cache-Control": "no-store"})
        else:
            self.send(200, echo, {"Cache-Control": "no-store"})

    def log_message(self, *_):
        pass

    def handle(self):
        try:
            super().handle()
        except (OSError, ValueError):
            pass  # The app cancelled the request or refused the certificate.


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, *_):
        pass


certificate, key, *command = sys.argv[1:]
http, https = Server(("127.0.0.1", 0), Handler), Server(("127.0.0.1", 0), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(certificate, key)
https.socket = context.wrap_socket(https.socket, server_side=True, do_handshake_on_connect=False)
for server in (http, https):
    threading.Thread(target=server.serve_forever, daemon=True).start()
addresses = {"{http}": f"http://127.0.0.1:{http.server_port}", "{https}": f"https://127.0.0.1:{https.server_port}"}
sys.exit(1 if subprocess.run([addresses.get(part, part) for part in command]).returncode else 0)
