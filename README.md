<div align="center">

<img src="docs/assets/hero.png" alt="veind — 2.1 MiB pure-Blood Cloudflare Tunnel daemon" width="100%">

<br>

**Drop-in Cloudflare Tunnel daemon and embeddable Blood library. `2.1 MiB` static binary. `3.3 MiB` peak RAM under sustained load.**

[Quick start](#quick-start) · [Benchmarks](#benchmarks) · [Drop-in migration](#drop-in-replacement-for-cloudflared) · [Architecture](#how-it-works) · [Embed in Blood](#embed-in-a-blood-app-no-sidecar) · [TLS options & trade-offs](#scope--honest-trade-offs)

</div>

---

`cloudflared` is a `36 MiB` Go binary that burns `36 MiB` of RAM at idle and `46+ MiB` under sustained load just to multiplex HTTP/2 frames over an outbound TLS socket.

`veind` is a clean-room Cloudflare Tunnel implementation written in **[Blood](https://github.com/anomalyco/blood)** (`0.0.28`) — no Go runtime, no garbage collector, no OpenSSL, and `allow_ffi: false` in the core library and static `musl` daemon. It compiles to a **`2.11 MiB`** static ARM64 binary (`1.87 MiB` macOS), idles at **`2.64 MiB` RSS (`0.64 MiB` heap)**, stays at **`3.29 MiB` peak RSS** across a 60-second soak and `10 MiB` streaming transfers (**`14×` less RAM** and **`21.6×` less heap** than `cloudflared`), and uses **`3.5–4.2×` less CPU**.

For deployments that want Amazon's audited BoringSSL fork for TLS 1.3 without system OpenSSL, `veind` also ships an optional **`veind-awslc`** build (`3.27 MiB` macOS, statically linked AWS-LC `v5.19.0`) sharing 100% of the same protocol and CLI code.

> **Why `veind`?** Arteries push outward; veins carry traffic back through one-way valves — outbound-only connections to Cloudflare Edge with zero open inbound ports.

It started inside [Project Biscuit](https://github.com/Ciphore/biscuit) to serve a live public site off a 2016 Amazon Echo Dot (`512 MiB` RAM, quad Cortex-A53). Once the connector beat stock `cloudflared` across every resource metric on that box, we pulled it out, added `cloudflared` YAML configs with linear-time RE2 ingress regexes, keep-alive origin pooling, HTTP/2 PING dead-NAT detection, and zero-downtime draining, and packaged it as a standalone tool.

---

## Benchmarks

Measured back-to-back against official unmodified **`cloudflared 2026.11.2`** (`linux-arm64`) on a quad-core Cortex-A53 running Linux `7.0` ARM64 (`512 MiB` RAM), over live Cloudflare Edge Quick Tunnels (`2` HA connections) to the exact same loopback HTTP/1.1 + streaming + WebSocket origin (`0` errors across all runs):

<div align="center">
  <img src="docs/assets/benchmarks.png" alt="veind 0.2.0 vs official cloudflared 2026.11.2 benchmarks" width="100%">
</div>

| Metric | `cloudflared` (QUIC) | `cloudflared` (HTTP/2) | **`veind 0.2.0` (HTTP/2)** | Delta |
|---|---:|---:|---:|---:|
| **Static binary (ARM64)** | `36.07 MiB` | `36.07 MiB` | **`2.11 MiB`** (`1.87 MiB` macOS) | **`17.1×` smaller** |
| **Idle RSS (`VmRSS` / anon)** | `36.40` / `14.93 MiB` | `35.77` / `14.61 MiB` | **`2.64` / `0.64 MiB`** | **`13.8×` less RAM** (`23×` less heap) |
| **Peak RSS under 60s soak (`VmHWM`)** | `45.91 MiB` (`23.89` anon) | `46.03 MiB` (`24.45` anon) | **`3.29 MiB`** (`1.13` anon) | **`14.0×` less RAM** (`21.6×` less heap) |
| **RSS drift during 60s soak** | `44.10 → 45.71 MiB` | `42.37 → 45.96 MiB` | **`3.04 → 3.13 MiB`** (`+0.08`) | **flat** |
| **OS threads** | `11` | `12` | **`4`** | **`3.0×` fewer** |
| **CPU / req (`512` burst @ 16 conc)** | `2.21 ms` | `1.78 ms` | **`0.51 ms`** | **`4.3×` less CPU** (`3.5×` vs H2) |
| **CPU / req (`60s` soak, ~13.5k reqs)** | `2.02 ms` | `1.66 ms` | **`0.48 ms`** | **`4.2×` less CPU** (`3.5×` vs H2) |
| **60s sustained throughput (`0` err)** | `234.0 req/s` (`14,007` ok) | `228.0 req/s` (`13,635` ok) | **`226.2 req/s`** (`13,549` ok) | **parity** (internet-bound) |
| **10 MiB streaming DL (SHA-256)** | `4.01 MiB/s` (`44.1 MiB` HWM) | `4.20 MiB/s` (`42.4 MiB` HWM) | **`4.07 MiB/s`** (**`3.18 MiB`** HWM) | **parity at `13.3×` less RAM** |
| **4 MiB streaming UL (SHA-256)** | `1.65 MiB/s` (OK) | `1.62 MiB/s` (OK) | **`1.38 MiB/s`** (OK) | **verified** |
| **Live WebSocket (`10` echo frames)** | `10/10` (`48.6 ms` avg) | `10/10` (`39.0 ms` avg) | **`10/10`** (`46.9 ms` avg) | **verified** |

> **Streaming & AWS-LC verification:** Peak RSS during the `10 MiB` download stayed at **`3.18 MiB`**, confirming bounded H2 flow-control streaming without full-body buffering. On macOS ARM64, the optional **`veind-awslc`** (`3.27 MiB`, statically linked AWS-LC) passed the same live suite (`10 MiB` DL `4.01 MiB/s` SHA-256 OK, `4 MiB` UL `2.45 MiB/s` SHA-256 OK, `10/10` WS OK, `6,547/6,547` OK over 30s soak at `0.17 ms` CPU/req and flat `19.20 → 19.44 MiB` RSS).

Want to verify on your own machine? Run the included head-to-head harness (spins up an ephemeral local origin and benchmarks `veind` vs `cloudflared` over live Quick Tunnels):

```sh
# Fast burst comparison
./scripts/bench-vs-cloudflared.sh --requests 256 --concurrency 16

# Full burst + 10 MiB streaming download/upload + WebSocket echo + 60s soak
./scripts/bench-vs-cloudflared.sh --requests 512 --concurrency 16 --payload-mb 10 --ws --soak-secs 60
```

---

## Quick Start

### Install a prebuilt binary (no Blood compiler required)

```sh
# Default: pure-Blood zero-FFI static binary (Linux x86_64/arm64 musl & macOS Apple Silicon) — SHA-256 verified
curl -fsSL https://raw.githubusercontent.com/Ciphore/veind/main/scripts/install.sh | sh

# Optional: statically linked AWS-LC TLS 1.3 variant (Linux x86_64/arm64 glibc & macOS Apple Silicon)
curl -fsSL https://raw.githubusercontent.com/Ciphore/veind/main/scripts/install.sh | VEIND_TLS=awslc sh
```

Or run the **~2 MiB** multi-arch `FROM scratch` container (`linux/amd64` + `linux/arm64`) directly:

```sh
docker run --rm -e TUNNEL_TOKEN="$TUNNEL_TOKEN" ghcr.io/ciphore/veind:latest tunnel run
```

Or build from source (requires [Blood](https://github.com/anomalyco/blood) `0.0.28` and Clang `16+`):

```sh
git clone https://github.com/Ciphore/veind.git
cd veind
./scripts/build-release.sh          # pure-Blood static binary -> dist/veind
./scripts/build-release.sh --awslc  # AWS-LC TLS 1.3 binary    -> dist/veind-awslc
```

### Expose a local server immediately (no Cloudflare account required)

```sh
# Exact same syntax as cloudflared
veind tunnel --url http://127.0.0.1:3000

# Structured JSON logs (for scripts, CI, or log pipelines) + Prometheus metrics
veind quick --url http://127.0.0.1:3000 --output json --metrics 127.0.0.1:20241
```

### Run a production named tunnel

```sh
# 1. Zero Trust dashboard token (or $TUNNEL_TOKEN)
veind tunnel run --token "$TUNNEL_TOKEN"

# 2. Existing cloudflared config.yml (send SIGHUP to hot-reload ingress with zero downtime)
veind run --config /etc/veind/config.yml

# 3. Validate rules (including path regex syntax) or test which rule catches a URL offline
veind tunnel ingress validate -c deploy/config.example.yml
veind tunnel ingress rule https://api.example.com/v1/users -c deploy/config.example.yml
```

<div align="center">
  <img src="docs/assets/cli-preview.png" alt="veind CLI quick tunnel, ingress validation, and Prometheus metrics output" width="100%">
</div>

---

## Drop-In Replacement for `cloudflared`

Most people run `cloudflared` in one of three ways: a dashboard token in Docker, a systemd service with `config.yml`, or `cloudflared tunnel --url` during local dev. `veind` matches those directly so you don't have to rewrite your scripts or YAML files:

- **CLI & env-var parity:** `veind tunnel run`, `veind tunnel --url`, `veind tunnel ingress validate`, `veind tunnel ingress rule`, `--no-autoupdate` (accepted as no-op), `--ha-connections`, `--region us`, `--edge-ip-version auto|4|6`, `--grace-period 30s`, `--http-host-header`, `--origin-server-name`, `--match-sni-to-host`, `--origin-ca-pool`, `--metrics`, `--loglevel`, `--output json` — plus full Docker/systemd `TUNNEL_*` env vars (`TUNNEL_TOKEN`, `TUNNEL_TOKEN_FILE`, `TUNNEL_CRED_FILE`, `TUNNEL_CONFIG`, `TUNNEL_URL`, `TUNNEL_METRICS`, `TUNNEL_LOGLEVEL`, `TUNNEL_LOG_OUTPUT`, `TUNNEL_EDGE_IP_VERSION`, `TUNNEL_REGION`, `TUNNEL_HA_CONNECTIONS`, `TUNNEL_GRACE_PERIOD`, `TUNNEL_ORIGIN_CA_POOL`, `TUNNEL_TRANSPORT_PROTOCOL`).
- **Full `config.yml`, RE2 path regexes & `SIGHUP` hot-reload:** parses standard `cloudflared` YAML configs via Blood's zero-FFI `yaml` package — including global & per-rule `originRequest` inheritance, Go durations (`30s`, `500ms`, `1m30s`), wildcard hostnames (`*.staging.example.com`), linear-time Thompson-NFA RE2 path regexes (`^/items/[0-9]+$`, `^/(api|graphql)/v[12]/[^/]+$`, `(?i)^/healthz$`), `http://`, `https://`, `unix:/path`, `tcp://`, `ssh://`, `rdp://`, `smb://`, `hello_world`, and `http_status:NNN`. Invalid regex syntax is rejected at validation time. Send `SIGHUP` (or `systemctl reload veind`) to atomically reload local `config.yml` rules without dropping connections; invalid YAML keeps the active routing table intact. See [`deploy/config.example.yml`](deploy/config.example.yml).
- **Remote Zero Trust hot-reload:** handles Cloudflare's live `update-configuration` stream and atomically swaps routing tables without dropping active streams.
- **Pooled HTTP/1.1 & HTTPS keep-alive upstreams:** reuses open TCP, Unix, and **established TLS 1.3** origin sockets across requests (with automatic one-shot retry if an idle socket was closed by the upstream).
- **Dead-NAT detection & zero-502 rolling deploys:** sends RFC 9113 HTTP/2 `PING` keepalive probes after 25s of edge silence and automatically rotates to a fresh edge IP if a NAT silently blackholes the socket (`10s` ACK timeout, exposed via `veind_h2_pings_sent_total` / `veind_h2_ping_timeouts_total`). On `SIGINT`/`SIGTERM`, sends Cap'n Proto `UnregisterConnection`, drains in-flight streams up to `--grace-period` (default `30s`), then closes cleanly with HTTP/2 `GOAWAY` and TLS `close_notify`. Press `Ctrl+C` twice to force exit.

### Run in a `~2 MiB` scratch Docker container or hardened systemd unit

```sh
# Pull the ~2 MiB multi-arch FROM scratch image (non-root UID 65532 + CA bundle)
docker pull ghcr.io/ciphore/veind:latest

# Or build locally from source / drop into Docker Compose & systemd
cp deploy/compose.yaml compose.yaml      # mem_limit: 16m, read_only: true
cp deploy/veind.service /etc/systemd/system/veind.service
systemctl reload veind                   # SIGHUP zero-downtime config.yml reload
```

---

## How It Works

`veind`'s core library implements the Cloudflare Tunnel v2 protocol cleanly from scratch using only Blood's standard library and official first-party `tls`, `http`, and `yaml` packages (`allow_ffi: false`):

<div align="center">
  <img src="docs/assets/architecture.png" alt="veind wire architecture diagram" width="100%">
</div>

| Layer | File | What it does |
|---|---|---|
| **Credentials & YAML** | [`src/token.blood`](src/token.blood), [`src/config.blood`](src/config.blood) | Dashboard tokens (`--token` / `--token-file` / `$TUNNEL_TOKEN`), `cloudflared` JSON credentials, and `config.yml` |
| **Quick Tunnels** | [`src/quick.blood`](src/quick.blood) | Direct TLS 1.3 `POST https://api.trycloudflare.com/tunnel` (no `curl`) |
| **Edge Discovery** | [`src/dns.blood`](src/dns.blood) | RFC 1035 DNS `SRV` + `A`/`AAAA` (UDP + TCP fallback), `region1`/`region2` pools, `--region us`, IPv4/IPv6 |
| **Edge Session** | [`src/conn.blood`](src/conn.blood), [`src/cf_roots.blood`](src/cf_roots.blood) | Pluggable TLS 1.3 pinned to Cloudflare's 3 Origin Root CAs (`h2.cftunnel.com`), role-inverted HTTP/2 (`H2Role.Server`), and HTTP/2 `PING` keepalive |
| **Control Plane** | [`src/capnp.blood`](src/capnp.blood) | Clean-room Cap'n Proto RPC: `Bootstrap`, `RegisterConnection`, `Finish(releaseResultCaps=false)`, `UnregisterConnection` |
| **Reverse Proxy** | [`src/proxy.blood`](src/proxy.blood), [`src/h1_stream.blood`](src/h1_stream.blood), [`src/h2_adapter.blood`](src/h2_adapter.blood) | Single-loop `epoll`/`kqueue` upstream mux, HTTP/1.1 + HTTPS keep-alive pool, chunked SSE, `101 → 200` WebSockets, raw TCP |
| **Ingress & Regex** | [`src/ingress.blood`](src/ingress.blood), [`src/regex.blood`](src/regex.blood) | Exact/wildcard host + zero-alloc linear-time Thompson-NFA RE2 path matcher, `originRequest` inheritance, offline `validate` & `rule` CLI |
| **Supervision & Metrics** | [`src/supervisor.blood`](src/supervisor.blood), [`src/metrics.blood`](src/metrics.blood) | Conn-0 registration gate, `EDUPCONN` IP rotation, `Waker` shutdown, Prometheus `/metrics` & `/ready` |
| **Optional AWS-LC Wrapper** | [`cmd/veind-awslc/`](cmd/veind-awslc/src/main.blood) | 8-line wrapper providing `tls.awslc.Live` (`AWS-LC v5.19.0`) over the exact same `veind.run_cli` entrypoint |

---

## Embed in a Blood App (No Sidecar)

If you're writing a server in Blood, you don't need a tunnel sidecar or a localhost reverse-proxy hop at all. Implement the `veind.OriginHandler` effect layer and connect straight to Cloudflare Edge in the same binary ([`examples/embed_handler.blood`](examples/embed_handler.blood)):

```blood
layer HelloApp: veind.OriginHandler {
    fn handle(req: veind.TunnelRequest) -> veind.TunnelResponse {
        let ip = req.header("cf-connecting-ip") ?? "unknown"
        veind.TunnelResponse.ok_json("{\"path\":\"${req.path}\",\"ip\":\"${ip}\"}\n")
    }
}

pub fn main() -> u8 {
    // Use `tls.Unaudited` for zero-FFI pure Blood (incl. static musl),
    // or swap in `tls.awslc.Sys, tls.awslc.Live` for statically linked AWS-LC.
    provide { std.sys.Host, std.tasks.PoolTasks, tls.Unaudited, HelloApp } {
        let qt = try veind.create_quick_tunnel("")?
        std.sys.Stdio.eprintln("Live at https://${qt.hostname}")
        veind.run_with_handler(veind.TunnelConfig.for_handler(move qt.creds))
        0u8
    }
}
```

---

## Scope & Honest Trade-Offs

We'd rather be direct about what `veind` does and doesn't try to do:

- **HTTP/2 edge transport (`TCP:7844`), not QUIC:** `veind` intentionally stays free of `libngtcp2` / OpenSSL. HTTP/2 over TLS 1.3 handles all HTTP, HTTPS, SSE, WebSocket, SSH, and TCP workloads, works cleanly behind restrictive firewalls that block UDP 7844, and uses `4.2×` less CPU than `cloudflared`'s QUIC transport at the same throughput. If you specifically need **WARP private-network UDP/ICMP routing** (`warp-routing`), stick with `cloudflared`.
- **No `noTLSVerify: true`:** Blood's `tls` package enforces strict X.509 validation by design. For local self-signed `https://` origins, pass the leaf cert or local CA to `--origin-ca-pool` / `originRequest.caPool` — Blood verifies it cryptographically as a pinned certificate, which is both easy and safer than disabling TLS checks.
- **Two TLS backends (`veind` vs `veind-awslc`) & pre-1.0 Blood status:** Built and locked against Blood `0.0.28` (`package.lock` included) using Blood's pluggable `tls.Tls` capability:
  - **`veind` (default, pure Blood, `allow_ffi: false`):** uses `tls.Unaudited` so static `musl` binaries (`2.11 MiB`) and the `FROM scratch` Docker image have zero C dependencies. Blood's pure-Blood TLS stack is pre-1.0 and unaudited upstream.
  - **`veind-awslc` (optional, `VEIND_TLS=awslc`):** thin wrapper in `cmd/veind-awslc/` providing `tls.awslc.Live` — statically links Amazon's **AWS-LC `v5.19.0`** (audited BoringSSL fork, zero system OpenSSL required) on Linux `x86_64`/`arm64` (glibc) and macOS Apple Silicon (`~3.3 MiB`). Note that Blood's pre-1.0 FFI binding layer around AWS-LC is itself still marked pre-alpha upstream, though all TLS cryptography and X.509 verification run inside AWS-LC.

---

## Testing & Cross-Compilation

```sh
# Unit + loopback integration suite (18 tests: Cap'n Proto, DNS, YAML config, RE2 NFA path regex +
# ReDoS safety, H2 PING keepalive, TUNNEL_* env vars, JSON logs, SIGHUP hot-reload, HTTP/1.1 streaming,
# keep-alive pooling, SSE, WebSockets, raw TCP)
blood check
blood test

# Static Linux ARM64 musl release binary (2.11 MiB, 0 ARMv8.2 LSE, hardware ARMv8 crypto)
BLOOD_CPU=cortex-a53+crypto ./scripts/build-release.sh --target aarch64-unknown-linux-musl

# Optional AWS-LC TLS 1.3 release binary (statically linked AWS-LC v5.19.0, zero OpenSSL)
./scripts/build-release.sh --awslc
```

---

## License

MIT — see [`LICENSE`](LICENSE).
