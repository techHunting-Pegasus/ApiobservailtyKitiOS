"""Local test server: HTTP and HTTPS (own certificate). Prints 'HTTP_PORT HTTPS_PORT', runs until killed."""
import functools, hashlib, json, ssl, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

connections, hits, events = 0, {}, []
lock = threading.Lock()

@functools.lru_cache
def big(n): return json.dumps({"items": [{"id": i, "name": "item", "token": "abc", "price": 9.5} for i in range(n)]}).encode()

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    disable_nagle_algorithm = True

    def setup(self):
        global connections
        with lock: connections += 1
        super().setup()

    def do_GET(self): self.reply(b"")
    def do_POST(self):
        self.reply(self.rfile.read(int(self.headers["Content-Length"])) if self.headers.get("Content-Length") else self.chunked())

    def chunked(self):
        data = b""
        while True:
            size = int(self.rfile.readline().strip() or b"0", 16)
            if size == 0: self.rfile.readline(); return data
            data += self.rfile.read(size); self.rfile.readline()

    def send(self, status, body, headers=()):
        body = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(status)
        for k, v in headers: self.send_header(k, v)
        self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(body)))
        self.end_headers(); self.wfile.write(body)

    def reply(self, body):
        url = urlparse(self.path); path = url.path; q = parse_qs(url.query)
        with lock: hits[self.path] = hits.get(self.path, 0) + 1
        if path == "/echo":
            self.send(200, {"cookie": self.headers.get("Cookie"), "auth": self.headers.get("Authorization"), "x": self.headers.get("X-App"),
                            "size": len(body), "md5": hashlib.md5(body).hexdigest(), "method": self.command, "sdk": self.headers.get("X-APIObservability-Session")})
        elif path == "/set-cookie": self.send(200, {}, [("Set-Cookie", f"{q['n'][0]}=1; Path=/; Max-Age=999")])
        elif path == "/basic":
            if self.headers.get("Authorization", "").startswith("Basic "): self.send(200, {"size": len(body), "md5": hashlib.md5(body).hexdigest()})
            else: self.send(401, {"no": 1}, [("WWW-Authenticate", f'Basic realm="{q.get("r", ["r"])[0]}"')])
        elif path in ("/r302", "/r307"): self.send(int(path[2:]), {"redirect": 1}, [("Location", "/echo")])
        elif path == "/cached": self.send(200, {"n": 1}, [("Cache-Control", "max-age=600")])
        elif path == "/slow": time.sleep(float(q["t"][0])); self.send(200, {})
        elif path == "/big": self.send(200, big(int(q["n"][0])))
        elif path == "/hits": self.send(200, {"n": hits.get(q["p"][0], 0)})
        elif path == "/connections": self.send(200, {"n": connections})
        elif path.endswith("/analytics/events"):
            with lock: events.extend(e["name"] for e in json.loads(body)["events"])
            self.send(200, {})
        elif path == "/events": self.send(200, {"names": events})
        else: self.send(404, {})
    def log_message(self, *_): pass
    def handle(self):
        try: super().handle()
        except (OSError, ValueError): pass

class Server(ThreadingHTTPServer):
    daemon_threads = True; request_queue_size = 512
    def handle_error(self, *_): pass

http, https = Server(("127.0.0.1", 0), Handler), Server(("127.0.0.1", 0), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); context.load_cert_chain(sys.argv[1], sys.argv[2])
https.socket = context.wrap_socket(https.socket, server_side=True, do_handshake_on_connect=False)
threading.Thread(target=https.serve_forever, daemon=True).start()
print(http.server_port, https.server_port, flush=True)
http.serve_forever()
