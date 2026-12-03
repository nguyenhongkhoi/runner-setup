"""peer_xfer.py -- copy files runner -> runner over Radmin, resumable, sha256-checked. Stdlib only.

Receiver (the runner that GETS the files; open the port first with peer_allow.ps1):
    python -I peer_xfer.py serve --bind <own Radmin IP> --port 18765 --dir <in_dir> --token <T>
Sender:
    python -I peer_xfer.py send --host <receiver IP> --port 18765 --dir <out_dir> --token <T> [--quit]

- Each file is sent in chunks (default 8 MB). The receiver appends to <name>.part only at the expected
  offset, so an interrupted send just resumes from what the receiver already has.
- At the end of each file the receiver checks sha256 and renames <name>.part -> <name>.
- Only plain file names (no folders) are accepted; every request needs the token.
- Log markers: SERVE_START / SERVE_EXIT, SEND_DONE / SEND_FAIL.
"""
import argparse
import hashlib
import hmac
import http.client
import http.server
import json
import os
import re
import sys
import time
import urllib.parse
from pathlib import Path

NAME_RE = re.compile(r"^[A-Za-z0-9._+\-]+$")


def log(msg):
    print(time.strftime("%Y-%m-%d %H:%M:%S"), msg, flush=True)


def sha256_file(p, buf=8 << 20):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        while True:
            b = f.read(buf)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


# ----------------------------------------------------------------------------- receiver
def make_handler(root: Path, token: str, state: dict):
    class H(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):  # quiet default log
            pass

        def _reply(self, code, obj):
            data = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def _auth(self):
            if not hmac.compare_digest(self.headers.get("X-Token", ""), token):
                self._drain()
                self._reply(403, {"error": "token"})
                return False
            return True

        def _drain(self):
            n = int(self.headers.get("Content-Length", "0") or 0)
            while n > 0:
                b = self.rfile.read(min(n, 1 << 20))
                if not b:
                    break
                n -= len(b)

        def _parse(self):
            u = urllib.parse.urlparse(self.path)
            q = dict(urllib.parse.parse_qsl(u.query))
            name = q.get("name", "")
            if name and not NAME_RE.match(name):
                return u.path, None, q
            return u.path, name, q

        def do_GET(self):
            if not self._auth():
                return
            path, name, _ = self._parse()
            if path != "/size" or not name:
                return self._reply(400, {"error": "bad request"})
            final, part = root / name, root / (name + ".part")
            if final.exists():
                return self._reply(200, {"size": final.stat().st_size, "done": True})
            return self._reply(200, {"size": part.stat().st_size if part.exists() else 0, "done": False})

        def do_PUT(self):
            if not self._auth():
                return
            path, name, q = self._parse()
            if path != "/put" or not name:
                self._drain()
                return self._reply(400, {"error": "bad request"})
            part = root / (name + ".part")
            have = part.stat().st_size if part.exists() else 0
            off = int(q.get("offset", "-1"))
            if off != have:
                self._drain()
                return self._reply(409, {"size": have})
            n = int(self.headers.get("Content-Length", "0") or 0)
            got = 0
            with open(part, "ab") as f:
                while got < n:
                    b = self.rfile.read(min(n - got, 1 << 20))
                    if not b:
                        break
                    f.write(b)
                    got += len(b)
            if got < n:  # broken upload: drop the incomplete tail so the next offset check is exact
                with open(part, "r+b") as f:
                    f.truncate(have)
                return self._reply(400, {"error": "short body", "size": have})
            state["bytes"] += got
            return self._reply(200, {"size": have + got})

        def do_POST(self):
            if not self._auth():
                return
            path, name, q = self._parse()
            self._drain()
            if path == "/quit":
                state["quit"] = True
                return self._reply(200, {"ok": True})
            if path != "/done" or not name:
                return self._reply(400, {"error": "bad request"})
            final, part = root / name, root / (name + ".part")
            if final.exists():
                return self._reply(200, {"ok": True, "already": True})
            if not part.exists():
                return self._reply(404, {"error": "no part"})
            h = sha256_file(part)
            if h != q.get("sha256", ""):
                part.unlink()
                log(f"HASH_MISMATCH {name} -> deleted, sender will resend")
                return self._reply(409, {"error": "sha256 mismatch", "size": 0})
            part.replace(final)
            log(f"FILE_OK {name} {final.stat().st_size} B")
            return self._reply(200, {"ok": True})

    return H


def serve(a):
    root = Path(a.dir)
    root.mkdir(parents=True, exist_ok=True)
    state = {"bytes": 0, "quit": False}
    srv = http.server.HTTPServer((a.bind, a.port), make_handler(root, a.token, state))
    srv.timeout = 5
    log(f"SERVE_START bind={a.bind}:{a.port} dir={root} pid={os.getpid()}")
    last = time.time()
    seen = 0
    while not state["quit"]:
        srv.handle_request()
        if state["bytes"] != seen:
            seen, last = state["bytes"], time.time()
        if a.idle_exit > 0 and time.time() - last > a.idle_exit:
            log(f"idle {a.idle_exit}s -> exit")
            break
    srv.server_close()
    log(f"SERVE_EXIT received={state['bytes']} B")


# ----------------------------------------------------------------------------- sender
class Peer:
    def __init__(self, host, port, token, timeout):
        self.host, self.port, self.token, self.timeout = host, port, token, timeout
        self.c = None

    def req(self, method, path, body=None):
        for attempt in range(2):
            if self.c is None:
                self.c = http.client.HTTPConnection(self.host, self.port, timeout=self.timeout)
            try:
                hdr = {"X-Token": self.token, "Content-Length": str(len(body) if body else 0)}
                self.c.request(method, path, body=body, headers=hdr)
                r = self.c.getresponse()
                return r.status, json.loads(r.read() or b"{}")
            except (OSError, http.client.HTTPException):
                self.c.close()
                self.c = None
                if attempt == 1:
                    raise


def send(a):
    src = Path(a.dir)
    files = sorted(p for p in src.iterdir() if p.is_file() and NAME_RE.match(p.name))
    total = sum(p.stat().st_size for p in files)
    log(f"SEND_START files={len(files)} total={total / 1e6:.1f} MB -> {a.host}:{a.port}")
    peer = Peer(a.host, a.port, a.token, a.timeout)
    chunk = a.chunk_mb << 20
    t0, sent = time.time(), 0
    for p in files:
        size = p.stat().st_size
        digest = sha256_file(p)
        qn = urllib.parse.quote(p.name)
        fails = 0
        while True:
            try:
                st, js = peer.req("GET", f"/size?name={qn}")
                if st != 200:
                    raise RuntimeError(f"size -> {st} {js}")
                if js["done"]:
                    log(f"skip (already there) {p.name}")
                    break
                off = js["size"]
                with open(p, "rb") as f:
                    while off < size:
                        f.seek(off)
                        body = f.read(min(chunk, size - off))
                        ts = time.time()
                        st, js = peer.req("PUT", f"/put?name={qn}&offset={off}", body)
                        if st != 200:
                            raise RuntimeError(f"put -> {st} {js}")
                        off = js["size"]
                        fails = 0  # progress made -> retry budget counts only consecutive failures
                        sent += len(body)
                        dt = max(time.time() - ts, 1e-6)
                        el = time.time() - t0
                        log(f"{p.name} {off / 1e6:.0f}/{size / 1e6:.0f} MB | chunk {len(body) / dt / 1e6:.2f} MB/s"
                            f" | avg {sent / max(el, 1e-6) / 1e6:.2f} MB/s | sent {sent / 1e6:.0f}/{total / 1e6:.0f} MB")
                st, js = peer.req("POST", f"/done?name={qn}&sha256={digest}")
                if st != 200:
                    raise RuntimeError(f"done -> {st} {js}")
                log(f"FILE_OK {p.name}")
                break
            except Exception as e:  # network hiccup / restart of receiver: wait and resume
                fails += 1
                log(f"retry {fails}/{a.retries} {p.name}: {e}")
                if fails >= a.retries:
                    log("SEND_FAIL")
                    sys.exit(2)
                time.sleep(min(60, 5 * fails))
    if a.quit:
        try:
            peer.req("POST", "/quit")
        except Exception:
            pass
    log(f"SEND_DONE files={len(files)} bytes={total} time={time.time() - t0:.0f}s")


def main():
    ap = argparse.ArgumentParser()
    sp = ap.add_subparsers(dest="cmd", required=True)
    s = sp.add_parser("serve")
    s.add_argument("--bind", required=True)
    s.add_argument("--port", type=int, default=18765)
    s.add_argument("--dir", required=True)
    s.add_argument("--token", required=True)
    s.add_argument("--idle-exit", type=int, default=3600, help="exit after N s without received bytes (0 = never)")
    c = sp.add_parser("send")
    c.add_argument("--host", required=True)
    c.add_argument("--port", type=int, default=18765)
    c.add_argument("--dir", required=True)
    c.add_argument("--token", required=True)
    c.add_argument("--chunk-mb", type=int, default=8)
    c.add_argument("--timeout", type=int, default=180)
    c.add_argument("--retries", type=int, default=60)
    c.add_argument("--quit", action="store_true", help="tell the receiver to exit when all files are sent")
    a = ap.parse_args()
    if len(a.token) < 16:
        ap.error("token too short (>= 16 chars)")
    serve(a) if a.cmd == "serve" else send(a)


if __name__ == "__main__":
    main()
