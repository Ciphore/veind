#!/usr/bin/env bash
set -euo pipefail

# Reproducible head-to-head benchmark: veind vs official cloudflared over live Cloudflare Edge.
#
# Starts a local HTTP/1.1 keep-alive + streaming + WebSocket origin on an ephemeral loopback port,
# launches each daemon against a free *.trycloudflare.com Quick Tunnel, and measures:
#   - Binary size, cold start time to first public HTTP 200, idle RSS, peak RSS, CPU ms/req,
#     throughput, and p50/p95/p99 latency on concurrent HTTPS requests
#   - Optional streaming large download + upload throughput & SHA-256 integrity (--payload-mb N)
#   - Optional live RFC 6455 WebSocket round-trip frames (--ws)
#   - Optional sustained soak test with RSS drift tracking (--soak-secs N)
#
# Usage:
#   ./scripts/bench-vs-cloudflared.sh
#   ./scripts/bench-vs-cloudflared.sh --requests 512 --concurrency 16
#   ./scripts/bench-vs-cloudflared.sh --requests 256 --payload-mb 10 --ws --soak-secs 60
#   ./scripts/bench-vs-cloudflared.sh --veind ./dist/veind-awslc --cloudflared $(which cloudflared)

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VEIND_BIN="${VEIND_BIN:-$ROOT/dist/veind}"
CLOUDFLARED_BIN="${CLOUDFLARED_BIN:-cloudflared}"
REQUESTS="${REQUESTS:-256}"
CONCURRENCY="${CONCURRENCY:-16}"
# Official cloudflared clamps Quick Tunnels to 1 HA connection internally; default to 1 for parity.
HA_CONNS="${HA_CONNS:-1}"
SKIP_QUIC="${SKIP_QUIC:-0}"
ORIGIN_CA="${ORIGIN_CA:-}"
PAYLOAD_MB="${PAYLOAD_MB:-0}"
SOAK_SECS="${SOAK_SECS:-0}"
RUN_WS="${RUN_WS:-0}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --veind) VEIND_BIN="$2"; shift 2 ;;
    --cloudflared) CLOUDFLARED_BIN="$2"; shift 2 ;;
    -n|--requests) REQUESTS="$2"; shift 2 ;;
    -c|--concurrency) CONCURRENCY="$2"; shift 2 ;;
    --ha) HA_CONNS="$2"; shift 2 ;;
    --origin-ca) ORIGIN_CA="$2"; shift 2 ;;
    --payload-mb) PAYLOAD_MB="$2"; shift 2 ;;
    --soak-secs) SOAK_SECS="$2"; shift 2 ;;
    --ws) RUN_WS=1; shift ;;
    --skip-quic) SKIP_QUIC=1; shift ;;
    -h|--help)
      sed -n '3,19p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [[ ! -x "$VEIND_BIN" ]]; then
  echo "error: veind binary not found at '$VEIND_BIN' (run ./scripts/build-release.sh first)" >&2
  exit 1
fi

command -v python3 >/dev/null 2>&1 || { echo "error: python3 is required" >&2; exit 1; }

HAS_CLOUDFLARED=0
if command -v "$CLOUDFLARED_BIN" >/dev/null 2>&1; then
  CLOUDFLARED_BIN="$(command -v "$CLOUDFLARED_BIN")"
  HAS_CLOUDFLARED=1
elif [[ -x "$CLOUDFLARED_BIN" ]]; then
  HAS_CLOUDFLARED=1
else
  echo "note: 'cloudflared' not found on PATH — benchmarking veind standalone."
fi

python3 - "$VEIND_BIN" "$CLOUDFLARED_BIN" "$HAS_CLOUDFLARED" "$REQUESTS" "$CONCURRENCY" "$HA_CONNS" "$SKIP_QUIC" "$ORIGIN_CA" "$PAYLOAD_MB" "$SOAK_SECS" "$RUN_WS" <<'PYEOF'
import base64
import concurrent.futures
import hashlib
import http.client
import http.server
import json
import os
import platform
import re
import signal
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse

veind_bin = sys.argv[1]
cfd_bin = sys.argv[2]
has_cfd = sys.argv[3] == "1"
total_reqs = int(sys.argv[4])
conc = int(sys.argv[5])
ha_conns = int(sys.argv[6])
skip_quic = sys.argv[7] == "1"
origin_ca = sys.argv[8]
payload_mb = int(sys.argv[9])
soak_secs = int(sys.argv[10])
run_ws = sys.argv[11] == "1"

IS_LINUX = platform.system() == "Linux"
CLK_TCK = os.sysconf("SC_CLK_TCK") if IS_LINUX else 100
WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

# Precompute one deterministic 64 KiB block for zero-overhead streaming download tests.
STREAM_CHUNK = bytes(((i * 31 + 17) & 0xFF) for i in range(65536))

def recv_exact(sock, n):
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError("unexpected EOF")
        buf.extend(chunk)
    return bytes(buf)

def ws_read_frame(sock):
    hdr = recv_exact(sock, 2)
    opcode = hdr[0] & 0x0F
    masked = (hdr[1] & 0x80) != 0
    length = hdr[1] & 0x7F
    if length == 126:
        length = struct.unpack("!H", recv_exact(sock, 2))[0]
    elif length == 127:
        length = struct.unpack("!Q", recv_exact(sock, 8))[0]
    mask = recv_exact(sock, 4) if masked else None
    payload = bytearray(recv_exact(sock, length)) if length > 0 else bytearray()
    if mask is not None:
        for i in range(len(payload)):
            payload[i] ^= mask[i & 3]
    return opcode, bytes(payload)

def ws_send_frame(sock, opcode, payload, masked=False):
    b0 = 0x80 | (opcode & 0x0F)
    n = len(payload)
    mask_bit = 0x80 if masked else 0x00
    if n < 126:
        hdr = struct.pack("!BB", b0, mask_bit | n)
    elif n < 65536:
        hdr = struct.pack("!BBH", b0, mask_bit | 126, n)
    else:
        hdr = struct.pack("!BBQ", b0, mask_bit | 127, n)
    if masked:
        m = os.urandom(4)
        out = bytearray(payload)
        for i in range(n):
            out[i] ^= m[i & 3]
        sock.sendall(hdr + m + bytes(out))
    else:
        sock.sendall(hdr + payload)

class BenchOriginHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        parsed = urllib.parse.urlsplit(self.path)
        if parsed.path == "/ws" and self.headers.get("Upgrade", "").lower() == "websocket":
            key = self.headers.get("Sec-WebSocket-Key", "").strip()
            accept = base64.b64encode(hashlib.sha1((key + WS_GUID).encode("ascii")).digest()).decode("ascii")
            resp = (
                "HTTP/1.1 101 Switching Protocols\r\n"
                "Upgrade: websocket\r\n"
                "Connection: Upgrade\r\n"
                f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
            ).encode("ascii")
            self.connection.sendall(resp)
            try:
                while True:
                    op, data = ws_read_frame(self.connection)
                    if op == 8:  # Close
                        ws_send_frame(self.connection, 8, data, masked=False)
                        break
                    elif op == 9:  # Ping -> Pong
                        ws_send_frame(self.connection, 10, data, masked=False)
                    elif op in (1, 2):  # Text / Binary echo
                        ws_send_frame(self.connection, op, data, masked=False)
            except Exception:
                pass
            self.close_connection = True
            return

        if parsed.path == "/download":
            qs = urllib.parse.parse_qs(parsed.query)
            mb = max(1, min(256, int(qs.get("mb", ["1"])[0])))
            chunks = mb * 16  # 16 * 64 KiB = 1 MiB
            total_bytes = chunks * len(STREAM_CHUNK)
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(total_bytes))
            self.send_header("Connection", "keep-alive")
            self.end_headers()
            for _ in range(chunks):
                self.wfile.write(STREAM_CHUNK)
            self.wfile.flush()
            return

        body = b"ok\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "keep-alive")
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        clen = int(self.headers.get("Content-Length", "0"))
        h = hashlib.sha256()
        rem = clen
        while rem > 0:
            data = self.rfile.read(min(65536, rem))
            if not data:
                break
            h.update(data)
            rem -= len(data)
        body = json.dumps({"bytes": clen - rem, "sha256": h.hexdigest()}).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "keep-alive")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        pass

class ReuseServer(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

srv = ReuseServer(("127.0.0.1", 0), BenchOriginHandler)
origin_port = srv.server_address[1]
srv_thread = threading.Thread(target=srv.serve_forever, daemon=True)
srv_thread.start()

def read_proc_stats(pid):
    """Returns (rss_mib, hwm_mib, cpu_sec, threads)."""
    if IS_LINUX:
        rss = hwm = 0.0
        threads = 0
        try:
            with open(f"/proc/{pid}/status", "r") as f:
                for line in f:
                    if line.startswith("VmRSS:"):
                        rss = int(line.split()[1]) / 1024.0
                    elif line.startswith("VmHWM:"):
                        hwm = int(line.split()[1]) / 1024.0
                    elif line.startswith("Threads:"):
                        threads = int(line.split()[1])
            with open(f"/proc/{pid}/stat", "r") as f:
                parts = f.read().rsplit(")", 1)[1].split()
                cpu_sec = (int(parts[11]) + int(parts[12])) / float(CLK_TCK)
        except Exception:
            cpu_sec = 0.0
        return rss, hwm, cpu_sec, threads
    else:
        try:
            out = subprocess.check_output(
                ["ps", "-p", str(pid), "-o", "rss=,time="], text=True
            ).strip()
            rss_kb, tstr = out.split()
            rss = int(rss_kb) / 1024.0
            segs = tstr.split(":")
            if len(segs) == 2:
                cpu_sec = int(segs[0]) * 60.0 + float(segs[1])
            elif len(segs) == 3:
                cpu_sec = int(segs[0]) * 3600.0 + int(segs[1]) * 60.0 + float(segs[2])
            else:
                cpu_sec = float(tstr)
            return rss, rss, cpu_sec, 0
        except Exception:
            return 0.0, 0.0, 0.0, 0

def resolve_a_1111(host):
    """Query 1.1.1.1:53 directly via UDP to avoid poisoning OS negative DNS caches."""
    q = bytearray(b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00")
    for label in host.rstrip(".").split("."):
        b = label.encode("ascii")
        q.append(len(b))
        q.extend(b)
    q.extend(b"\x00\x00\x01\x00\x01")
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(2.0)
    try:
        s.sendto(bytes(q), ("1.1.1.1", 53))
        data, _ = s.recvfrom(512)
        if len(data) < 12:
            return None
        ancount = (data[6] << 8) | data[7]
        if ancount == 0:
            return None
        off = 12
        while off < len(data) and data[off] != 0:
            off += 1 + data[off]
        off += 5
        for _ in range(ancount):
            if off >= len(data):
                break
            if (data[off] & 0xC0) == 0xC0:
                off += 2
            else:
                while off < len(data) and data[off] != 0:
                    off += 1 + data[off]
                off += 1
            if off + 10 > len(data):
                break
            rtype = (data[off] << 8) | data[off + 1]
            rdlen = (data[off + 8] << 8) | data[off + 9]
            off += 10
            if rtype == 1 and rdlen == 4 and off + 4 <= len(data):
                return socket.inet_ntoa(data[off:off + 4])
            off += rdlen
    except OSError:
        return None
    finally:
        s.close()
    return None

def wait_for_dns(host, timeout=30.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        ip = resolve_a_1111(host)
        if ip:
            return ip
        time.sleep(0.35)
    return None

class DirectHTTPSConnection(http.client.HTTPSConnection):
    """Connects to an already-resolved IP while preserving TLS SNI and Host header."""
    def __init__(self, host, ip, port=443, timeout=15, context=None):
        super().__init__(host, port, timeout=timeout, context=context)
        self._direct_ip = ip
    def connect(self):
        sock = socket.create_connection((self._direct_ip, self.port), self.timeout)
        self.sock = self._context.wrap_socket(sock, server_hostname=self.host)

def wait_for_http200(host, ip, timeout=35.0):
    ctx = ssl.create_default_context()
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            conn = DirectHTTPSConnection(host, ip, 443, timeout=4, context=ctx)
            conn.request("GET", "/healthz")
            resp = conn.getresponse()
            body = resp.read()
            conn.close()
            if resp.status == 200 and body.strip() == b"ok":
                return True
        except Exception:
            pass
        time.sleep(0.3)
    return False

KEEPALIVE_RECYCLE_EXCS = (
    http.client.RemoteDisconnected,
    http.client.BadStatusLine,
    ConnectionResetError,
    BrokenPipeError,
    ssl.SSLEOFError,
)

def run_load(host, ip, n_reqs, workers):
    ctx = ssl.create_default_context()
    per_w = [n_reqs // workers + (1 if i < (n_reqs % workers) else 0) for i in range(workers)]
    lats = []
    errs = 0
    ka_reconnects = 0
    lock = threading.Lock()

    def worker(count):
        nonlocal errs, ka_reconnects
        local_lats = []
        local_errs = 0
        local_ka = 0
        conn = None
        for _ in range(count):
            t0 = time.monotonic()
            ok = False
            for attempt in range(2):
                reused = conn is not None
                try:
                    if conn is None:
                        conn = DirectHTTPSConnection(host, ip, 443, timeout=10, context=ctx)
                    conn.request("GET", "/healthz", headers={"Connection": "keep-alive"})
                    r = conn.getresponse()
                    b = r.read()
                    if r.status == 200 and b.strip() == b"ok":
                        ok = True
                        break
                    # Never retry HTTP 4xx/5xx or bad bodies — count immediately as an error.
                    conn.close()
                    conn = None
                    break
                except KEEPALIVE_RECYCLE_EXCS:
                    if conn is not None:
                        try: conn.close()
                        except Exception: pass
                        conn = None
                    # Only reconnect once when an already-open keep-alive socket was recycled by the peer.
                    if reused and attempt == 0:
                        local_ka += 1
                        continue
                    break
                except Exception:
                    if conn is not None:
                        try: conn.close()
                        except Exception: pass
                        conn = None
                    break
            dt = (time.monotonic() - t0) * 1000.0
            if ok:
                local_lats.append(dt)
            else:
                local_errs += 1
        if conn is not None:
            try: conn.close()
            except Exception: pass
        with lock:
            lats.extend(local_lats)
            errs += local_errs
            ka_reconnects += local_ka

    t_start = time.monotonic()
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        futs = [ex.submit(worker, c) for c in per_w if c > 0]
        for f in futs:
            f.result()
    elapsed = time.monotonic() - t_start
    lats.sort()
    def pct(p):
        if not lats: return 0.0
        idx = min(len(lats) - 1, int(len(lats) * p / 100.0))
        return lats[idx]
    return {
        "ok": len(lats),
        "err": errs,
        "ka_reconnects": ka_reconnects,
        "elapsed": elapsed,
        "rps": len(lats) / elapsed if elapsed > 0 else 0.0,
        "p50": pct(50),
        "p95": pct(95),
        "p99": pct(99),
    }

def run_streaming_transfer(host, ip, mb):
    """Downloads `mb` MiB and uploads `min(mb, 4)` MiB with end-to-end SHA-256 verification."""
    ctx = ssl.create_default_context()
    expected_dl_hash = hashlib.sha256()
    for _ in range(mb * 16):
        expected_dl_hash.update(STREAM_CHUNK)
    expected_dl_hex = expected_dl_hash.hexdigest()

    # Streaming download
    t0 = time.monotonic()
    conn = DirectHTTPSConnection(host, ip, 443, timeout=60, context=ctx)
    conn.request("GET", f"/download?mb={mb}")
    resp = conn.getresponse()
    got_hash = hashlib.sha256()
    got_bytes = 0
    while True:
        chunk = resp.read(65536)
        if not chunk:
            break
        got_hash.update(chunk)
        got_bytes += len(chunk)
    conn.close()
    dl_s = time.monotonic() - t0
    dl_ok = (resp.status == 200 and got_bytes == mb * 1048576 and got_hash.hexdigest() == expected_dl_hex)

    # Streaming upload (capped at 4 MiB for crisp turnaround on residential uplinks)
    up_mb = min(mb, 4)
    up_body = STREAM_CHUNK * (up_mb * 16)
    up_hex = hashlib.sha256(up_body).hexdigest()
    t1 = time.monotonic()
    conn2 = DirectHTTPSConnection(host, ip, 443, timeout=60, context=ctx)
    conn2.request("POST", "/upload", body=up_body, headers={"Content-Type": "application/octet-stream"})
    resp2 = conn2.getresponse()
    rbody = resp2.read()
    conn2.close()
    up_s = time.monotonic() - t1
    up_ok = False
    try:
        j = json.loads(rbody)
        up_ok = (resp2.status == 200 and j.get("bytes") == len(up_body) and j.get("sha256") == up_hex)
    except Exception:
        pass

    return {
        "dl_mb": mb,
        "dl_mibs": (got_bytes / 1048576.0) / dl_s if dl_s > 0 else 0.0,
        "dl_ok": dl_ok,
        "up_mb": up_mb,
        "up_mibs": (len(up_body) / 1048576.0) / up_s if up_s > 0 else 0.0,
        "up_ok": up_ok,
    }

def run_websocket_check(host, ip, frames=10):
    """Performs a live RFC 6455 WebSocket upgrade over Cloudflare Edge and echoes `frames` messages."""
    ctx = ssl.create_default_context()
    raw = socket.create_connection((ip, 443), timeout=10)
    tls_sock = ctx.wrap_socket(raw, server_hostname=host)
    tls_sock.settimeout(10)
    key = base64.b64encode(os.urandom(16)).decode("ascii")
    expected_accept = base64.b64encode(hashlib.sha1((key + WS_GUID).encode("ascii")).digest()).decode("ascii")
    req = (
        f"GET /ws HTTP/1.1\r\n"
        f"Host: {host}\r\n"
        f"Upgrade: websocket\r\n"
        f"Connection: Upgrade\r\n"
        f"Sec-WebSocket-Key: {key}\r\n"
        f"Sec-WebSocket-Version: 13\r\n\r\n"
    ).encode("ascii")
    tls_sock.sendall(req)
    hdr_buf = bytearray()
    while b"\r\n\r\n" not in hdr_buf:
        c = tls_sock.recv(1024)
        if not c:
            raise EOFError("WS handshake EOF")
        hdr_buf.extend(c)
    hdr_txt = hdr_buf.split(b"\r\n\r\n", 1)[0].decode("latin1")
    if "101" not in hdr_txt.splitlines()[0] or expected_accept not in hdr_txt:
        tls_sock.close()
        return {"ok": False, "frames": 0, "avg_ms": 0.0}

    rtts = []
    ok_count = 0
    for i in range(frames):
        payload = (f"veind-ws-frame-{i}-" + ("x" * (64 if i < frames - 1 else 4096))).encode("ascii")
        t0 = time.monotonic()
        ws_send_frame(tls_sock, 1, payload, masked=True)
        op, echoed = ws_read_frame(tls_sock)
        dt = (time.monotonic() - t0) * 1000.0
        if op == 1 and echoed == payload:
            ok_count += 1
            rtts.append(dt)
    try:
        ws_send_frame(tls_sock, 8, b"\x03\xe8", masked=True)
    except Exception:
        pass
    tls_sock.close()
    return {
        "ok": ok_count == frames,
        "frames": ok_count,
        "avg_ms": (sum(rtts) / len(rtts)) if rtts else 0.0,
    }

def run_soak(host, ip, pid, duration_s, workers):
    """Sustains concurrent HTTPS traffic for `duration_s` seconds and tracks RSS stability."""
    ctx = ssl.create_default_context()
    stop_at = time.monotonic() + duration_s
    ok = 0
    errs = 0
    ka_reconnects = 0
    lock = threading.Lock()
    rss_start, _, cpu_start, _ = read_proc_stats(pid)
    rss_samples = [rss_start]

    def worker():
        nonlocal ok, errs, ka_reconnects
        conn = None
        l_ok = l_err = l_ka = 0
        while time.monotonic() < stop_at:
            hit = False
            for attempt in range(2):
                reused = conn is not None
                try:
                    if conn is None:
                        conn = DirectHTTPSConnection(host, ip, 443, timeout=10, context=ctx)
                    conn.request("GET", "/healthz", headers={"Connection": "keep-alive"})
                    r = conn.getresponse()
                    b = r.read()
                    if r.status == 200 and b.strip() == b"ok":
                        hit = True
                        break
                    # Never retry HTTP 4xx/5xx or bad bodies — count immediately as an error.
                    conn.close()
                    conn = None
                    break
                except KEEPALIVE_RECYCLE_EXCS:
                    if conn is not None:
                        try: conn.close()
                        except Exception: pass
                        conn = None
                    # Only reconnect once on stale keep-alive peer recycle; report count explicitly.
                    if reused and attempt == 0:
                        l_ka += 1
                        continue
                    break
                except Exception:
                    if conn is not None:
                        try: conn.close()
                        except Exception: pass
                        conn = None
                    break
            if hit:
                l_ok += 1
            else:
                l_err += 1
        if conn is not None:
            try: conn.close()
            except Exception: pass
        with lock:
            ok += l_ok
            errs += l_err
            ka_reconnects += l_ka

    stop_mon = threading.Event()
    def monitor():
        while not stop_mon.is_set():
            r, _, _, _ = read_proc_stats(pid)
            rss_samples.append(r)
            stop_mon.wait(5.0)
    mon_t = threading.Thread(target=monitor, daemon=True)
    mon_t.start()

    t0 = time.monotonic()
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        futs = [ex.submit(worker) for _ in range(workers)]
        for f in futs:
            f.result()
    elapsed = time.monotonic() - t0
    stop_mon.set()
    mon_t.join(timeout=1.0)
    rss_end, hwm_end, cpu_end, _ = read_proc_stats(pid)
    rss_samples.append(rss_end)
    return {
        "secs": elapsed,
        "ok": ok,
        "err": errs,
        "ka_reconnects": ka_reconnects,
        "rps": ok / elapsed if elapsed > 0 else 0.0,
        "rss_start": rss_start,
        "rss_end": rss_end,
        "rss_peak": max(max(rss_samples), hwm_end),
        "cpu_ms_req": max(0.0, (cpu_end - cpu_start) * 1000.0) / max(1, ok),
    }

def bench_one(label, cmd, bin_path, is_veind):
    bin_mib = os.path.getsize(bin_path) / (1024.0 * 1024.0)
    env = os.environ.copy()
    if origin_ca:
        env["SSL_CERT_FILE"] = origin_ca

    print(f"==> Benchmarking {label} ({bin_mib:.2f} MiB)...", flush=True)
    log_f = tempfile.NamedTemporaryFile(mode="w+", delete=False)
    t_launch = time.monotonic()
    proc = subprocess.Popen(cmd, stdout=log_f, stderr=subprocess.STDOUT, env=env)

    url = None
    url_re = re.compile(r"https://([a-z0-9-]+\.trycloudflare\.com)")
    deadline = t_launch + 30.0
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            break
        log_f.seek(0)
        text = log_f.read()
        if is_veind:
            for line in text.splitlines():
                line = line.strip()
                if line.startswith("{") and '"url"' in line:
                    try:
                        obj = json.loads(line)
                        if "url" in obj and obj["url"].startswith("https://"):
                            url = obj["url"]
                            break
                    except Exception:
                        pass
        if url is None:
            for m in url_re.finditer(text):
                if m.group(1) != "api.trycloudflare.com":
                    url = m.group(0)
                    break
        if url:
            break
        time.sleep(0.15)

    if not url:
        proc.terminate()
        log_f.seek(0)
        print(f"FAILED to get Quick Tunnel URL for {label}:\n{log_f.read()}", file=sys.stderr)
        os.unlink(log_f.name)
        return None

    host = urllib.parse.urlparse(url).hostname
    ip = wait_for_dns(host, timeout=30.0)
    if not ip:
        proc.terminate()
        os.unlink(log_f.name)
        print(f"FAILED resolving {host} via 1.1.1.1 for {label}", file=sys.stderr)
        return None
    if not wait_for_http200(host, ip, timeout=35.0):
        proc.terminate()
        os.unlink(log_f.name)
        print(f"FAILED waiting for HTTP 200 on {url} ({ip}) for {label}", file=sys.stderr)
        return None

    cold_s = time.monotonic() - t_launch
    time.sleep(1.0)
    idle_rss, _, cpu_before, _ = read_proc_stats(proc.pid)

    peak_rss = idle_rss
    stop_poll = threading.Event()
    def poll_rss():
        nonlocal peak_rss
        while not stop_poll.is_set():
            r, h, _, _ = read_proc_stats(proc.pid)
            peak_rss = max(peak_rss, r, h)
            time.sleep(0.08)
    poller = threading.Thread(target=poll_rss, daemon=True)
    poller.start()

    res = run_load(host, ip, total_reqs, conc)
    stop_poll.set()
    poller.join(timeout=1.0)

    r_after, h_after, cpu_after, _ = read_proc_stats(proc.pid)
    peak_rss = max(peak_rss, r_after, h_after)
    cpu_delta_ms = max(0.0, (cpu_after - cpu_before) * 1000.0)
    cpu_per_req = cpu_delta_ms / max(1, res["ok"])

    stream_res = None
    if payload_mb > 0:
        stream_res = run_streaming_transfer(host, ip, payload_mb)
        r_s, h_s, _, _ = read_proc_stats(proc.pid)
        peak_rss = max(peak_rss, r_s, h_s)

    ws_res = None
    if run_ws:
        ws_res = run_websocket_check(host, ip, frames=10)

    soak_res = None
    if soak_secs > 0:
        soak_res = run_soak(host, ip, proc.pid, soak_secs, conc)
        peak_rss = max(peak_rss, soak_res["rss_peak"])

    proc.send_signal(signal.SIGINT)
    try:
        proc.wait(timeout=8)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
    log_f.close()
    os.unlink(log_f.name)

    return {
        "label": label,
        "bin_mib": bin_mib,
        "cold_s": cold_s,
        "idle_mib": idle_rss,
        "peak_mib": peak_rss,
        "cpu_ms_req": cpu_per_req,
        "rps": res["rps"],
        "p50": res["p50"],
        "p99": res["p99"],
        "ok": res["ok"],
        "err": res["err"],
        "ka_reconnects": res["ka_reconnects"],
        "stream": stream_res,
        "ws": ws_res,
        "soak": soak_res,
    }

runs = []
veind_cmd = [
    veind_bin, "quick",
    "--url", f"http://127.0.0.1:{origin_port}",
    "--ha", str(ha_conns),
    "--grace-period", "3s",
    "--output", "json",
]
if origin_ca:
    veind_cmd.extend(["--origin-ca", origin_ca])

r_veind = bench_one("veind (HTTP/2)", veind_cmd, veind_bin, True)
if r_veind:
    runs.append(r_veind)

if has_cfd:
    cfd_h2 = [
        cfd_bin, "tunnel", "--no-autoupdate",
        "--protocol", "http2",
        "--ha-connections", str(ha_conns),
        "--url", f"http://127.0.0.1:{origin_port}",
    ]
    r_h2 = bench_one("cloudflared (HTTP/2)", cfd_h2, cfd_bin, False)
    if r_h2:
        runs.append(r_h2)

    if not skip_quic:
        cfd_quic = [
            cfd_bin, "tunnel", "--no-autoupdate",
            "--protocol", "quic",
            "--ha-connections", str(ha_conns),
            "--url", f"http://127.0.0.1:{origin_port}",
        ]
        r_q = bench_one("cloudflared (QUIC)", cfd_quic, cfd_bin, False)
        if r_q:
            runs.append(r_q)

srv.shutdown()

print()
print(f"Results ({total_reqs} HTTPS requests @ {conc} conc, HA={ha_conns}, {platform.system()} {platform.machine()}):")
print(f"{'Daemon':<22} {'Binary':>9} {'Cold':>7} {'Idle RSS':>10} {'Peak RSS':>10} {'CPU/req':>9} {'Req/s':>8} {'p50/p99 ms':>14} {'Err':>5} {'KA-rec':>6}")
print("-" * 109)
for r in runs:
    print(
        f"{r['label']:<22} "
        f"{r['bin_mib']:>6.2f} MiB "
        f"{r['cold_s']:>6.2f}s "
        f"{r['idle_mib']:>7.2f} MiB "
        f"{r['peak_mib']:>7.2f} MiB "
        f"{r['cpu_ms_req']:>6.2f} ms "
        f"{r['rps']:>8.1f} "
        f"{r['p50']:>6.1f}/{r['p99']:<6.1f} "
        f"{r['err']:>5d} "
        f"{r['ka_reconnects']:>6d}"
    )

if any(r["stream"] or r["ws"] or r["soak"] for r in runs):
    print()
    print("Extended streaming / WebSocket / soak results:")
    for r in runs:
        parts = [f"{r['label']}:"]
        if r["stream"]:
            s = r["stream"]
            parts.append(
                f"DL {s['dl_mb']}MiB={s['dl_mibs']:.2f} MiB/s ({'OK' if s['dl_ok'] else 'FAIL'}), "
                f"UL {s['up_mb']}MiB={s['up_mibs']:.2f} MiB/s ({'OK' if s['up_ok'] else 'FAIL'})"
            )
        if r["ws"]:
            w = r["ws"]
            parts.append(f"WS={w['frames']}/10 ({'OK' if w['ok'] else 'FAIL'}, avg {w['avg_ms']:.1f}ms)")
        if r["soak"]:
            k = r["soak"]
            parts.append(
                f"Soak {k['secs']:.0f}s: {k['ok']} ok / {k['err']} err ({k['ka_reconnects']} ka-rec, {k['rps']:.1f} req/s), "
                f"RSS {k['rss_start']:.2f}->{k['rss_end']:.2f} MiB (peak {k['rss_peak']:.2f}), "
                f"CPU {k['cpu_ms_req']:.2f}ms/req"
            )
        print("  " + " | ".join(parts))
PYEOF
