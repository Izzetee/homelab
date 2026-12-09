#!/usr/bin/env python3
"""Self-test of tools/penpot/penpot-export against a fake MCP server on 127.0.0.1 (no network, no real key).
The exporter is loaded in-process; the test replaces its module constants URL and BACKOFF, which is the only hook.
Prints `ok <case>` or `FAIL <case>` per check; exit 1 when any failed."""
import base64, contextlib, importlib.util, hashlib, io, json, os, shutil, sys, tempfile, threading, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from importlib.machinery import SourceFileLoader

HERE = os.path.dirname(os.path.abspath(__file__))


def load():
    """A fresh copy of the exporter (its opener is built at import); the test constants are set on it."""
    loader = SourceFileLoader("penpot_export", os.path.join(os.path.dirname(HERE), "penpot-export"))
    spec = importlib.util.spec_from_loader("penpot_export", loader)
    assert spec is not None
    m = importlib.util.module_from_spec(spec)
    loader.exec_module(m)
    setattr(m, "BACKOFF", 0)
    return m


mod = load()
KEY = "canary-key-" + "q" * 16  # built here, no literal that looks like a credential
PNG = b"\x89PNG\r\n\x1a\n"
fails = 0


def ok(name):
    print("ok  ", name)


def check(cond, name):
    global fails
    if cond:
        ok(name)
    else:
        fails += 1
        print("FAIL", name)


def png(bid):
    return PNG + b"fixture-" + bid.encode()


class State:
    def __init__(self):
        self.reset()

    def reset(self, mode="sse"):
        self.mode, self.calls, self.deletes, self.elsewhere, self.proxy, self.auth_bad, self.n503 = mode, 0, 0, 0, 0, 0, 0
        self.requests = 0


S = State()


class Fake(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def reply(self, code, body=b"", ctype="application/json", headers=()):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def rpc(self, msg, result=None, error=None):
        body = {"jsonrpc": "2.0", "id": msg["id"]}
        body.update({"error": {"code": -1, "message": "server text " + KEY}} if error else {"result": result})
        data = json.dumps(body).encode()
        if S.mode == "json":
            return self.reply(200, data, "application/json", [("Mcp-Session-Id", "sess-1")])
        self.reply(200, b"event: message\ndata: " + data + b"\n\n", "text/event-stream", [("Mcp-Session-Id", "sess-1")])

    def do_GET(self):
        if self.path == "/elsewhere":
            S.elsewhere += 1
        self.reply(200, b"{}")

    def do_DELETE(self):
        S.requests += 1
        S.deletes += 1
        S.auth_bad += self.headers.get("Authorization") != "Bearer " + KEY
        self.reply(200)

    def do_POST(self):
        msg = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        if self.path == "/elsewhere":
            S.elsewhere += 1
            return self.reply(200, b"{}")
        if self.path == "/r302":
            return self.reply(302, headers=[("Location", f"http://127.0.0.1:{PORT}/elsewhere")])
        S.requests += 1
        S.auth_bad += self.headers.get("Authorization") != "Bearer " + KEY
        if S.mode == "redirect":
            return self.reply(302, headers=[("Location", f"http://127.0.0.1:{PORT}/elsewhere")])
        method = msg.get("method")
        if method == "initialize":
            return self.rpc(msg, {"protocolVersion": "2025-06-18", "capabilities": {}})
        if method == "notifications/initialized":
            return self.reply(202)
        S.calls += 1
        bid = msg["params"]["arguments"]["shapeId"]
        if S.mode == "503once" and S.n503 == 0:
            S.n503 = 1
            return self.reply(503)
        if S.mode == "cut" and bid == "bad":  # promises 1000 bytes, sends a few, closes
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", "1000")
            self.end_headers()
            self.wfile.write(b'event: message\ndata: {"jsonrpc":')
            self.close_connection = True
            return
        if S.mode == "deep":
            return self.reply(200, b"[" * 100000 + b"]" * 100000)
        if S.mode == "iserror":
            return self.rpc(msg, {"isError": True, "content": [{"type": "text", "text": "x"}]})
        if S.mode == "rpcerror":
            return self.rpc(msg, error=True)
        data = base64.b64encode(png(bid)).decode()
        if S.mode == "notpng":
            data = base64.b64encode(b"GIF89a-not-png").decode()
        if S.mode == "badb64":
            data = "***not base64***"
        self.rpc(msg, {"content": [{"type": "image", "data": data, "mimeType": "image/png"}]})


class Proxy(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def handle_one(self):
        S.proxy += 1
        self.send_response(502)
        self.send_header("Content-Length", "0")
        self.end_headers()

    do_GET = do_POST = do_DELETE = do_CONNECT = handle_one


def serve(handler):
    srv = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


srv, psrv = serve(Fake), serve(Proxy)
PORT, PPORT = srv.server_address[1], psrv.server_address[1]
URL = f"http://127.0.0.1:{PORT}/mcp"
setattr(mod, "URL", URL)
tmp = tempfile.mkdtemp(prefix="test-export.", dir=os.environ.get("TMPDIR") or None)


def frames(name):
    d = os.path.join(tmp, name)
    os.mkdir(d)
    return d


def run(dest, ids, key=KEY):
    """Call main in-process; returns (rc, stdout+stderr)."""
    old = os.environ.get("PENPOT_MCP_KEY")
    os.environ.pop("PENPOT_MCP_KEY", None)
    if key:
        os.environ["PENPOT_MCP_KEY"] = key
    buf, rc = io.StringIO(), 0
    with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(buf):
        try:
            rc = mod.main(["penpot-export", dest, *ids])
        except SystemExit as e:
            rc = 1
            if isinstance(e.code, str):
                print(e.code)
    os.environ.pop("PENPOT_MCP_KEY", None)
    if old is not None:
        os.environ["PENPOT_MCP_KEY"] = old
    return rc, buf.getvalue()


def mode600(p):
    return (os.stat(p).st_mode & 0o777) == 0o600


def sha(p):
    return hashlib.sha256(open(p, "rb").read()).hexdigest()


def leftovers(d):
    return [f for f in os.listdir(d) if f.startswith(".penpot-export-")]


outputs = []

# ---- success, SSE and JSON
for m in ("sse", "json"):
    S.reset(m)
    d = frames("ok-" + m)
    rc, out = run(d, ["b1", "b2"])
    outputs.append(out)
    good = rc == 0 and "exported 2/2" in out and all(
        open(os.path.join(d, b + ".png"), "rb").read() == png(b) and mode600(os.path.join(d, b + ".png")) for b in ("b1", "b2"))
    check(good, f"{m} success: 2 boards, files mode 600, bytes as served")
    check(S.deletes == 1 and S.auth_bad == 0 and not leftovers(d), f"{m}: session closed once, auth ok on every request, no temp file")

# ---- failures per board
for m, line in (("iserror", "tool error"), ("rpcerror", "rpc error"), ("notpng", "not a PNG"), ("badb64", "bad response")):
    S.reset(m)
    d = frames("f-" + m)
    rc, out = run(d, ["bx"])
    outputs.append(out)
    check(rc == 1 and f"FAIL bx {line}" in out and "Traceback" not in out and not os.listdir(d), f"{m}: FAIL bx {line}, rc 1, no file")
    if m == "iserror":
        check(S.calls == 5, "tool error: five tools/call attempts")
    if m == "rpcerror":
        check("server text" not in out, "rpc error: server text not printed")

S.reset("503once")
d = frames("f-503")
rc, out = run(d, ["bx"])
outputs.append(out)
check(rc == 0 and "attempt=2" in out, "503 then OK: attempt=2")

# ---- a body cut short, and a body nested too deep: a fixed reason, no traceback, the next board still goes, the session is closed
S.reset("cut")
d = frames("cut")
rc, out = run(d, ["bad", "good"])
outputs.append(out)
check(rc == 1 and "FAIL bad IncompleteRead" in out and "ok good.png" in out and "Traceback" not in out and S.deletes == 1
      and os.path.exists(os.path.join(d, "good.png")) and not os.path.exists(os.path.join(d, "bad.png")),
      "body cut short: FAIL with the type name, no traceback, the other board exported, DELETE sent")
S.reset("deep")
rc, out = run(frames("deep"), ["bx"])
outputs.append(out)
check(rc == 1 and "FAIL bx bad response" in out and "Traceback" not in out and S.deletes == 1, "a deeply nested body: bad response, no traceback")

# ---- redirect: control with the default opener, then the exporter
S.reset()
urllib.request.build_opener().open(urllib.request.Request(f"http://127.0.0.1:{PORT}/r302", b"{}", method="POST")).read()
check(S.elsewhere >= 1, "control: a default opener follows a 302")
S.reset("redirect")
rc, out = run(frames("redir"), ["bx"])
outputs.append(out)
check(rc == 1 and "FAIL initialize HTTPError" in out and S.elsewhere == 0, "302 on every POST: FAIL initialize HTTPError, nothing followed")

# ---- proxy: control, then the exporter
saved = {k: os.environ.pop(k, None) for k in ("no_proxy", "NO_PROXY", "http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY")}
for k in ("http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY"):
    os.environ[k] = f"http://127.0.0.1:{PPORT}"
S.reset()
try:
    urllib.request.build_opener().open(urllib.request.Request(f"http://127.0.0.1:{PORT}/x"), timeout=5).read()
except Exception:
    pass
check(S.proxy >= 1, "control: a default opener uses the proxy of the environment")
S.reset()
mod = load()  # built with the proxy variables set: only its own opener keeps the proxy out
setattr(mod, "URL", URL)
d = frames("proxy")
rc, out = run(d, ["b1"])
outputs.append(out)
check(rc == 0 and "exported 1/1" in out and S.proxy == 0, "proxy variables set: export works, no request reaches the proxy")
for k, v in saved.items():
    os.environ.pop(k, None)
    if v is not None:
        os.environ[k] = v

# ---- refused before any request
S.reset()
rc, out = run(frames("badid"), ["../x", "a/b", "a b", "", "abc\n"])
check(rc == 1 and "FAIL invalid board id(s): 5" in out and S.requests == 0, "five invalid ids: FAIL, no request")
rc, out = run(frames("nokey"), ["b1"], key="")
check(rc == 1 and "FAIL PENPOT_MCP_KEY not set" in out and S.requests == 0, "key unset: FAIL, no request")
link = os.path.join(tmp, "dirlink")
os.symlink(frames("real"), link)
rc, out = run(link, ["b1"])
rc2, out2 = run(os.path.join(tmp, "missing"), ["b1"])
check(rc == 1 and rc2 == 1 and "FAIL frames dir" in out and "FAIL frames dir" in out2 and S.requests == 0, "frames dir a symlink or missing: FAIL, no request")

# ---- a planted symlink <id>.png is replaced, its target stays
S.reset()
d = frames("plant")
victim = os.path.join(tmp, "victim")
open(victim, "wb").write(b"keep")
before = sha(victim)
os.symlink(victim, os.path.join(d, "b1.png"))
rc, out = run(d, ["b1"])
p = os.path.join(d, "b1.png")
check(rc == 0 and not os.path.islink(p) and open(p, "rb").read() == png("b1") and sha(victim) == before, "planted symlink replaced, its target unchanged")

# ---- the key is nowhere in output or files
blob = "".join(outputs).encode()
for root, _, files in os.walk(tmp):
    for f in files:
        if not os.path.islink(os.path.join(root, f)):
            blob += open(os.path.join(root, f), "rb").read()
check(KEY.encode() not in blob, "key in no output and no file")
check(not any(leftovers(os.path.join(tmp, n)) for n in os.listdir(tmp) if os.path.isdir(os.path.join(tmp, n)) and not os.path.islink(os.path.join(tmp, n))),
      "no temp file left in any frames dir")

shutil.rmtree(tmp)
srv.shutdown()
psrv.shutdown()
sys.exit(1 if fails else 0)
