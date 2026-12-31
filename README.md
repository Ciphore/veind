<div align="center">

<img src="docs/assets/hero.png" alt="veind — 1.9 MiB pure-Blood Cloudflare Tunnel daemon" width="100%">

<br>

**Drop-in Cloudflare Tunnel daemon and embeddable Blood library. `1.9 MiB` static binary. `2.3 MiB` RAM.**

[Quick start](#quick-start) · [Benchmarks](#benchmarks) · [Drop-in migration](#drop-in-replacement-for-cloudflared) · [Architecture](#how-it-works) · [Embed in Blood](#embed-in-a-blood-app-no-sidecar) · [Trade-offs](#scope--honest-trade-offs)

</div>

---

`cloudflared` is a `35 MiB` Go binary that burns `25–30 MiB` of RAM at idle (and `100+ MiB` under load) just to multiplex HTTP/2 frames over an outbound TLS socket.

`veind` is a clean-room Cloudflare Tunnel implementation written entirely in **[Blood](https://github.com/anomalyco/blood)** — no Go runtime, no garbage collector, no OpenSSL, and `allow_ffi: false`. It compiles to a **`1.6–1.9 MiB`** static binary, idles at **`2.3 MiB` RSS (`0.49 MiB` heap)**, and uses **`6–7×` less CPU** than official `cloudflared` on real hardware.

> **Why `veind`?** Arteries push outward; veins carry traffic back through one-way valves — outbound-only connections to Cloudflare Edge with zero open inbound ports.

It started inside [Project Biscuit](https://github.com/Ciphore/biscuit) to serve a live public site off a 2016 Amazon Echo Dot (`512 MiB` RAM, quad Cortex-A53). Once the connector beat stock `cloudflared` across every metric on that box, we pulled it out, added `cloudflared` YAML configs, keep-alive origin pooling, and zero-downtime draining, and packaged it as a standalone tool.

---

## Benchmarks

Measured back-to-back against official `cloudflared 2026.11.2` on a quad-core Cortex-A53 running Linux `7.0` ARM64 (`512 MiB` RAM), forwarding `512` live public HTTPS requests (`16` concurrent clients) over Cloudflare Edge to the same local HTTP/1.1 origin (`0` errors on all three runs):

<div align="center">
  <img src="docs/assets/benchmarks.png" alt="veind 0.1.0 vs official cloudflared 2026.11.2 benchmarks" width="100%">
</div>

| Metric | `cloudflared` (QUIC) | `cloudflared` (HTTP/2) | **`veind` (HTTP/2)** | Delta |
|---|---:|---:|---:|---:|
| **Static binary (ARM64)** | `35.37 MiB` | `35.37 MiB` | **`1.88 MiB`** (`1.6 MiB` macOS) | **`18.8×` smaller** |
| **Cold start → edge ready** | `8.42 s` | `7.62 s` | **`3.11 s`** (`2` HA conns) | **`2.7×` faster** |
| **Idle RSS (`VmRSS` / anon)** | `22.30` / `9.59 MiB` | `24.33` / `9.46 MiB` | **`2.28` / `0.49 MiB`** | **`10.7×` less RAM** |
| **Peak RSS under load (`VmHWM`)** | `26.86 MiB` | `30.20 MiB` | **`2.45 MiB`** | **`12.3×` less RAM** |
| **OS threads** | `11` | `11` | **`4`** (2 HA + metrics) | **`2.8×` fewer** |
| **CPU time / request** | `4.51 ms` | `3.55 ms` | **`0.61 ms`** | **`7.4×` less CPU** |
| **Live public throughput** | `157.1 req/s` | `164.2 req/s` | **`169.8 req/s`** | **fastest** |
| **Live public p50 / p99** | `76.9 / 220.9 ms` | `73.5 / 261.0 ms` | **`67.9 / 215.5 ms`** | **lowest latency** |

Want to verify on your own machine? Run the included head-to-head harness (spins up an ephemeral local origin and benchmarks `veind` vs `cloudflared` over live Quick Tunnels):

```sh
./scripts/bench-vs-cloudflared.sh --requests 256 --concurrency 16
```

---

## Quick Start

### Install a prebuilt binary (no Blood compiler required)

```sh
# Linux (x86_64 / arm64 static musl) & macOS (Apple Silicon) — verifies SHA-256
curl -fsSL https://raw.githubusercontent.com/Ciphore/veind/main/scripts/install.sh | sh
```

Or run the **~2 MiB** multi-arch `FROM scratch` container (`linux/amd64` + `linux/arm64`) directly:

```sh
docker run --rm -e TUNNEL_TOKEN="$TUNNEL_TOKEN" ghcr.io/ciphore/veind:latest tunnel run
```

Or build from source (requires [Blood](https://github.com/anomalyco/blood) `0.0.28` and Clang `16+`):

```sh
git clone https://github.com/Ciphore/veind.git
cd veind
./scripts/build-release.sh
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

# 3. Validate rules or test which rule catches a URL offline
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
- **Full `config.yml` support & `SIGHUP` hot-reload:** parses standard `cloudflared` YAML configs via Blood's zero-FFI `yaml` package — including global & per-rule `originRequest` inheritance, Go durations (`30s`, `500ms`, `1m30s`), wildcard hostnames (`*.staging.example.com`), path regexes (`^/v1(/.*)?$`), `http://`, `https://`, `unix:/path`, `tcp://`, `ssh://`, `rdp://`, `smb://`, `hello_world`, and `http_status:NNN`. Send `SIGHUP` (or `systemctl reload veind`) to atomically reload local `config.yml` rules without dropping connections; invalid YAML keeps the active routing table intact. See [`deploy/config.example.yml`](deploy/config.example.yml).
- **Remote Zero Trust hot-reload:** handles Cloudflare's live `update-configuration` stream and atomically swaps routing tables without dropping active streams.
- **Pooled HTTP/1.1 & HTTPS keep-alive upstreams:** reuses open TCP, Unix, and **established TLS 1.3** origin sockets across requests (with automatic one-shot retry if an idle socket was closed by the upstream).
- **Zero-502 rolling deploys:** on `SIGINT`/`SIGTERM`, sends Cap'n Proto `UnregisterConnection` so Cloudflare stops routing new requests, drains in-flight streams up to `--grace-period` (default `30s`), then closes cleanly with HTTP/2 `GOAWAY` and TLS `close_notify`. Press `Ctrl+C` twice to force exit.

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

`veind` implements the Cloudflare Tunnel v2 protocol cleanly from scratch using only Blood's standard library and official first-party `tls`, `http`, and `yaml` packages (`allow_ffi: false`):

<div align="center">
  <img src="docs/assets/architecture.png" alt="veind wire architecture diagram" width="100%">
</div>

| Layer | File | What it does |
|---|---|---|
| **Credentials & YAML** | [`src/token.blood`](src/token.blood), [`src/config.blood`](src/config.blood) | Dashboard tokens (`--token` / `--token-file` / `$TUNNEL_TOKEN`), `cloudflared` JSON credentials, and `config.yml` |
| **Quick Tunnels** | [`src/quick.blood`](src/quick.blood) | Pure-Blood TLS 1.3 `POST https://api.trycloudflare.com/tunnel` (no `curl`) |
| **Edge Discovery** | [`src/dns.blood`](src/dns.blood) | RFC 1035 DNS `SRV` + `A`/`AAAA` (UDP + TCP fallback), `region1`/`region2` pools, `--region us`, IPv4/IPv6 |
| **Edge Session** | [`src/conn.blood`](src/conn.blood), [`src/cf_roots.blood`](src/cf_roots.blood) | Pure-Blood TLS 1.3 pinned to Cloudflare's 3 Origin Root CAs (`h2.cftunnel.com`) + role-inverted HTTP/2 (`H2Role.Server`) |
| **Control Plane** | [`src/capnp.blood`](src/capnp.blood) | Clean-room Cap'n Proto RPC: `Bootstrap`, `RegisterConnection`, `Finish(releaseResultCaps=false)`, `UnregisterConnection` |
| **Reverse Proxy** | [`src/proxy.blood`](src/proxy.blood), [`src/h1_stream.blood`](src/h1_stream.blood), [`src/h2_adapter.blood`](src/h2_adapter.blood) | Single-loop `epoll`/`kqueue` upstream mux, HTTP/1.1 + HTTPS keep-alive pool, chunked SSE, `101 → 200` WebSockets, raw TCP |
| **Ingress Router** | [`src/ingress.blood`](src/ingress.blood) | Exact/wildcard host + path routing, `originRequest` inheritance, offline `validate` & `rule` matching |
| **Supervision & Metrics** | [`src/supervisor.blood`](src/supervisor.blood), [`src/metrics.blood`](src/metrics.blood) | Conn-0 registration gate, `EDUPCONN` IP rotation, `Waker` shutdown, Prometheus `/metrics` & `/ready` |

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

- **HTTP/2 edge transport (`TCP:7844`), not QUIC:** `veind` intentionally stays `allow_ffi: false` with zero OpenSSL or `libngtcp2` dependencies. HTTP/2 over TLS 1.3 handles all HTTP, HTTPS, SSE, WebSocket, SSH, and TCP workloads, works cleanly behind restrictive firewalls that block UDP 7844, and beat `cloudflared`'s QUIC transport on both CPU and tail latency in our benchmarks. If you specifically need **WARP private-network UDP/ICMP routing** (`warp-routing`), stick with `cloudflared`.
- **No `noTLSVerify: true`:** Blood's `tls` package enforces strict X.509 validation by design. For local self-signed `https://` origins, pass the leaf cert or local CA to `--origin-ca-pool` / `originRequest.caPool` — Blood verifies it cryptographically as a pinned certificate, which is both easy and safer than disabling TLS checks.
- **Blood toolchain & pluggable TLS:** Built and locked against Blood `0.0.28` (`package.lock` included) using Blood's explicit `tls.Tls` capability. The standalone CLI provides `tls.Unaudited` so static `musl` and `FROM scratch` binaries stay `allow_ffi: false` and `~1.9 MiB` (note that Blood's pure-Blood TLS backend is still early pre-alpha and unaudited upstream). Blood apps embedding `veind` on Linux glibc, macOS, or Windows can swap in Blood `0.0.28`'s statically linked AWS-LC backend (`tls.awslc.Live`) at their `provide` boundary with zero changes to `veind`.

---

## Testing & Cross-Compilation

```sh
# Unit + loopback integration suite (16 tests: Cap'n Proto, DNS, YAML config, TUNNEL_* env vars,
# JSON log escaping, SIGHUP hot-reload + rollback, 1-byte HTTP/1.1 streaming parser, keep-alive pooling, SSE, WS, TCP)
blood check
blood test

# Static Linux ARM64 musl release binary (~1.9 MiB, 0 ARMv8.2 LSE, hardware ARMv8 crypto)
BLOOD_CPU=cortex-a53+crypto ./scripts/build-release.sh --target aarch64-unknown-linux-musl
```

---

## License

MIT — see [`LICENSE`](LICENSE).
