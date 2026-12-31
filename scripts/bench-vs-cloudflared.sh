#!/usr/bin/env bash
set -euo pipefail

# Reproducible head-to-head benchmark: veind vs official cloudflared over live Cloudflare Edge.
#
# Starts a local HTTP/1.1 keep-alive origin on an ephemeral loopback port, launches each
# daemon against a free *.trycloudflare.com Quick Tunnel, measures binary size, cold start
# time to first public HTTP 200, idle RSS, peak RSS under concurrent HTTPS load, CPU ms/req,
# throughput, and p50/p95/p99 latency, and prints a comparison table.
#
# Usage:
#   ./scripts/bench-vs-cloudflared.sh
#   ./scripts/bench-vs-cloudflared.sh --requests 512 --concurrency 16
#   ./scripts/bench-vs-cloudflared.sh --veind ./dist/veind --cloudflared $(which cloudflared)

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VEIND_BIN="${VEIND_BIN:-$ROOT/dist/veind}"
CLOUDFLARED_BIN="${CLOUDFLARED_BIN:-cloudflared}"
REQUESTS="${REQUESTS:-256}"
CONCURRENCY="${CONCURRENCY:-16}"
HA_CONNS="${HA_CONNS:-2}"
SKIP_QUIC="${SKIP_QUIC:-0}"
ORIGIN_CA="${ORIGIN_CA:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --veind) VEIND_BIN="$2"; shift 2 ;;
    --cloudflared) CLOUDFLARED_BIN="$2"; shift 2 ;;
    -n|--requests) REQUESTS="$2"; shift 2 ;;
    -c|--concurrency) CONCURRENCY="$2"; shift 2 ;;
    --ha) HA_CONNS="$2"; shift 2 ;;
    --origin-ca) ORIGIN_CA="$2"; shift 2 ;;
    --skip-quic) SKIP_QUIC=1; shift ;;
    -h|--help)
      sed -n '3,16p' "$0" | sed 's/^# \{0,1\}//'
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

python3 - "$VEIND_BIN" "$CLOUDFLARED_BIN" "$HAS_CLOUDFLARED" "$REQUESTS" "$CONCURRENCY" "$HA_CONNS" "$SKIP_QUIC" "$ORIGIN_CA" <<'PYEOF'
import concurrent.futures
import http.client
import http.server
import json
import os
import platform
import re
import signal
import socket
import ssl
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

IS_LINUX = platform.system() == "Linux"
CLK_TCK = os.sysconf("SC_CLK_TCK") if IS_LINUX else 100

class HealthHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def do_GET(self):
        body = b"ok\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "keep-alive")
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, format, *args):
        pass

class ReuseServer(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

srv = ReuseServer(("127.0.0.1", 0), HealthHandler)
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
            # Parse MM:SS.cc or HH:MM:SS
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
    """Query 1.1.1.1:53 directly via UDP to avoid poisoning OS negative DNS caches (e.g. macOS mDNSResponder)."""
    q = bytearray(b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00")
    for label in host.rstrip(".").split("."):
        b = label.encode("ascii")
        q.append(len(b))
        q.extend(b)
    q.extend(b"\x00\x00\x01\x00\x01")  # QTYPE=A, QCLASS=IN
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
        # Skip question section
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
    def __init__(self, host, ip, port=443, timeout=10, context=None):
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

def run_load(host, ip, n_reqs, workers):
    ctx = ssl.create_default_context()
    per_w = [n_reqs // workers + (1 if i < (n_reqs % workers) else 0) for i in range(workers)]
    lats = []
    errs = 0
    lock = threading.Lock()

    def worker(count):
        nonlocal errs
        local_lats = []
        local_errs = 0
        conn = None
        for _ in range(count):
            t0 = time.monotonic()
            ok = False
            for attempt in range(2):
                try:
                    if conn is None:
                        conn = DirectHTTPSConnection(host, ip, 443, timeout=10, context=ctx)
                    conn.request("GET", "/healthz", headers={"Connection": "keep-alive"})
                    r = conn.getresponse()
                    b = r.read()
                    if r.status == 200 and b.strip() == b"ok":
                        ok = True
                        break
                    conn.close()
                    conn = None
                except Exception:
                    if conn is not None:
                        try: conn.close()
                        except Exception: pass
                        conn = None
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
        "elapsed": elapsed,
        "rps": len(lats) / elapsed if elapsed > 0 else 0.0,
        "p50": pct(50),
        "p95": pct(95),
        "p99": pct(99),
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
            m = url_re.search(text)
            if m:
                url = m.group(0)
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
print(f"{'Daemon':<22} {'Binary':>9} {'Cold':>7} {'Idle RSS':>10} {'Peak RSS':>10} {'CPU/req':>9} {'Req/s':>8} {'p50/p99 ms':>14} {'Err':>5}")
print("-" * 102)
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
        f"{r['err']:>5d}"
    )
PYEOF
