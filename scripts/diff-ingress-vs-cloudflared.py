#!/usr/bin/env python3
"""
Differential compatibility suite: veind vs official cloudflared.

Generates and evaluates 1,000+ ingress routing, RE2 path regex, hostname wildcard,
URL normalization, rule-precedence, and malformed-config validation cases directly
against both `veind tunnel ingress` and `cloudflared tunnel ingress`, asserting
100% decision agreement.

Usage:
  python3 scripts/diff-ingress-vs-cloudflared.py \
      --veind ./dist/veind \
      --cloudflared /path/to/cloudflared
"""
import argparse
import concurrent.futures
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile
import time


def yaml_single_quote(s: str) -> str:
    return "'" + s.replace("'", "''") + "'"


def parse_rule_service(stdout: str, stderr: str) -> str:
    txt = stdout + "\n" + stderr
    m = re.search(r"http://127\.0\.0\.1:(\d+)", txt)
    if m:
        return f"http://127.0.0.1:{m.group(1)}"
    m = re.search(r"http_status:(\d+)", txt)
    if m:
        return f"http_status:{m.group(1)}"
    m = re.search(r"unix:([^\s\"']+)", txt)
    if m:
        return f"unix:{m.group(1)}"
    m = re.search(r"tcp://([^\s\"']+)", txt)
    if m:
        return f"tcp://{m.group(1)}"
    if "hello_world" in txt:
        return "hello_world"
    return f"UNKNOWN({txt.strip()!r})"


def run_rule_check(bin_path: str, is_cf: bool, cfg_path: str, url: str):
    if is_cf:
        cmd = [bin_path, "tunnel", "--config", cfg_path, "ingress", "rule", url]
    else:
        cmd = [bin_path, "tunnel", "ingress", "rule", url, "-c", cfg_path]
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=15)
    if p.returncode != 0:
        return ("ERR", (p.stderr or p.stdout).strip().splitlines()[-1] if (p.stderr or p.stdout).strip() else str(p.returncode))
    return ("OK", parse_rule_service(p.stdout, p.stderr))


def run_validate_check(bin_path: str, is_cf: bool, cfg_path: str):
    if is_cf:
        cmd = [bin_path, "tunnel", "--config", cfg_path, "ingress", "validate"]
    else:
        cmd = [bin_path, "tunnel", "ingress", "validate", "-c", cfg_path]
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=15)
    return p.returncode == 0, (p.stderr or p.stdout).strip()


def build_pattern_test_matrix():
    """Returns list of (pattern, [paths_to_test]) covering RE2 syntax exhaustively."""
    handcrafted = [
        # Reviewer & real-world Cloudflare Tunnel patterns
        (r"^/items/[0-9]+$", ["/items/42", "/items/0", "/items/999999", "/items/", "/items/abc", "/items/42/edit", "/v1/items/42", "/items/42?x=1", "/items/42#top"]),
        (r"^/items/[[:digit:]]+$", ["/items/42", "/items/0", "/items/abc", "/items/42a", "/items/"]),
        (r"^/items/[[:^digit:]]+$", ["/items/abc", "/items/---", "/items/42", "/items/a1", "/items/"]),
        (r"^/alpha/[[:alpha:]]+$", ["/alpha/abcXYZ", "/alpha/abc1", "/alpha/_", "/alpha/"]),
        (r"^/alnum/[[:alnum:]]+$", ["/alnum/abc123XYZ", "/alnum/abc_1", "/alnum/abc-1"]),
        (r"^/hex/[[:xdigit:]]{4,8}$", ["/hex/deadBEEF", "/hex/0123", "/hex/deadbeef0", "/hex/abc", "/hex/xyz1"]),
        (r"^/lower/[[:lower:]]+$", ["/lower/hello", "/lower/Hello", "/lower/HELLO"]),
        (r"^/upper/[[:upper:]]+$", ["/upper/HELLO", "/upper/Hello", "/upper/hello"]),
        (r"^/word/[[:word:]]+$", ["/word/foo_bar_42", "/word/foo-bar", "/word/foo.bar"]),
        (r"^/punct/[[:punct:]]+$", ["/punct/!.-_~", "/punct/abc", "/punct/a!"]),
        (r"^/graph/[[:graph:]]+$", ["/graph/a!9~", "/graph/a"]),
        (r"^/print/[[:print:]]+$", ["/print/abc123", "/print/!~"]),
        (r"^/ascii/[[:ascii:]]+$", ["/ascii/hello-123", "/ascii/"]),
        (r"^/blank/[[:blank:]a]+$", ["/blank/a", "/blank/aa", "/blank/b"]),
        (r"^/space/[[:space:]a]+$", ["/space/a", "/space/b"]),
        (r"^/cntrl/[^[:cntrl:]]+$", ["/cntrl/abc", "/cntrl/123"]),
        (r"^/mix/[[:digit:]a-f_-]+$", ["/mix/dead_09-f", "/mix/g", "/mix/DEAD"]),
        (r"^/mix/[[:^lower:][:digit:]]+$", ["/mix/ABC123", "/mix/abc", "/mix/123"]),
        (r"(?i)^/ci-posix/[[:lower:]]+$", ["/ci-posix/abc", "/ci-posix/ABC", "/ci-posix/AbC", "/ci-posix/123"]),
        (r"(?i)^/ci-posix-neg/[[:^lower:]]+$", ["/ci-posix-neg/123", "/ci-posix-neg/ABC", "/ci-posix-neg/abc", "/ci-posix-neg/---"]),
        (r"(?i)^/ci-upper/[[:upper:]]+$", ["/ci-upper/abc", "/ci-upper/ABC", "/ci-upper/123"]),
        (r"^/lit-posix/[[:]$", ["/lit-posix/[", "/lit-posix/:", "/lit-posix/a"]),
        # Named capture groups & non-capturing groups
        (r"^/users/(?P<user_id>[0-9]+)/posts/(?P<slug>[a-z0-9-]+)$", ["/users/42/posts/hello-world", "/users/abc/posts/hello", "/users/42/posts/HELLO", "/users/42/posts/"]),
        (r"^/(?:v1|v2|v3)/(?P<res>items|orders)/[0-9]{1,5}$", ["/v1/items/1", "/v2/orders/12345", "/v4/items/1", "/v1/orders/123456"]),
        # Word boundaries \b and \B
        (r"^/docs/\bapi\b", ["/docs/api", "/docs/api/", "/docs/api-v2", "/docs/apiv2", "/docs/api_v2", "/docs/myapi"]),
        (r"^/docs/\Bapi\B", ["/docs/myapiv2", "/docs/api", "/docs/api/", "/docs/myapi", "/docs/apiv2"]),
        # Anchors \A, \z, ^, $
        (r"\A/exact/path\z", ["/exact/path", "/exact/path/", "/pre/exact/path"]),
        (r"^/$", ["/", "", "/a", "//"]),
        (r"^$", ["", "/", "/a"]),
        # Unanchored substring matches
        (r"/api", ["/api", "/api/v1", "/v1/api/v2", "/apis", "/home"]),
        (r"healthz", ["/healthz", "/v1/healthz", "/healthz/live", "/health"]),
        # Alternation & empty branches
        (r"^/(foo|bar|baz)(/qux)?$", ["/foo", "/foo/qux", "/bar", "/bar/qux", "/baz/qux", "/qux", "/foo/bar"]),
        (r"^/opt/(a||b)/end$", ["/opt/a/end", "/opt/b/end", "/opt//end", "/opt/c/end"]),
        (r"^/v1(/.*)?$", ["/v1", "/v1/", "/v1/users/123", "/v10", "/api/v1"]),
        # Character classes edge cases
        (r"^/cls/[]a]+$", ["/cls/]", "/cls/a", "/cls/]a]", "/cls/b"]),
        (r"^/cls/[^]a]+$", ["/cls/b", "/cls/]", "/cls/a"]),
        (r"^/cls/[-a]+$", ["/cls/-", "/cls/a", "/cls/-a-", "/cls/b"]),
        (r"^/cls/[a-]+$", ["/cls/-", "/cls/a", "/cls/a-a", "/cls/b"]),
        (r"^/cls/[\d-z]+$", ["/cls/5", "/cls/-", "/cls/z", "/cls/a"]),
        (r"^/cls/[^/]+/edit$", ["/cls/item-1/edit", "/cls/a/b/edit", "/cls//edit"]),
        (r"^/cls/[\x41-\x43]+$", ["/cls/ABC", "/cls/A", "/cls/D", "/cls/abc"]),
        # Shorthand classes
        (r"^/sh/\d{4}-\w+\.(json|xml)$", ["/sh/2026-abc_1.json", "/sh/2026-x.xml", "/sh/202-abc.json", "/sh/2026-abcXjson", "/sh/2026-a-b.json"]),
        (r"^/sh/\D+/\W+/\S+$", ["/sh/abc/---/xyz", "/sh/123/---/xyz", "/sh/abc/foo/xyz"]),
        # Inline flags & scoping
        (r"(?i)^/healthz$", ["/healthz", "/HEALTHZ", "/HealthZ", "/healthz/"]),
        (r"(?i)^/a(?-i)b$", ["/ab", "/Ab", "/aB", "/AB"]),
        (r"^/(?i:api|admin)/v1$", ["/API/v1", "/Admin/v1", "/API/V1", "/api/v1"]),
        (r"^/(?i)foo|bar$", ["/FOO", "/foo", "/bar", "/BAR"]),
        (r"^/((?i)foo)|bar$", ["/FOO", "/foo", "/bar", "/BAR"]),
        (r"^/noop/(?)ok$", ["/noop/ok", "/noop/OK"]),
        (r"^/dots/(?s).+$", ["/dots/abc", "/dots/a.b", "/dots/"]),
        # Escapes & \Q...\E literal quoting
        (r"^/esc/\Q[a+b](c*)\E$", ["/esc/[a+b](c*)", "/esc/ab", "/esc/a+b"]),
        (r"^/esc/\Qab\E+$", ["/esc/ab", "/esc/abbb", "/esc/abab", "/esc/a"]),
        (r"^/esc/\x41\x{42}\103$", ["/esc/ABC", "/esc/abc", "/esc/ABD"]),
        (r"^/esc/a\/b\.c\-d\_e$", ["/esc/a/b.c-d_e", "/esc/a/bXc-d_e"]),
        # Quantifiers & counted repeats
        (r"^/q/a{0}$", ["/q/", "/q/a"]),
        (r"^/q/a{3}$", ["/q/aaa", "/q/aa", "/q/aaaa"]),
        (r"^/q/a{2,}$", ["/q/aa", "/q/aaaaa", "/q/a", "/q/"]),
        (r"^/q/a{2,4}$", ["/q/aa", "/q/aaa", "/q/aaaa", "/q/a", "/q/aaaaa"]),
        (r"^/q/a{1,3}?b$", ["/q/ab", "/q/aaab", "/q/aaaab", "/q/b"]),
        (r"^/q/(ab|cd){2,3}$", ["/q/abab", "/q/abcdcd", "/q/ab", "/q/abcdabcd"]),
        (r"^/q/a{}$", ["/q/a{}", "/q/a"]),
        (r"^/q/a{,2}$", ["/q/a{,2}", "/q/aa"]),
        (r"^/q/a{1,2,3}$", ["/q/a{1,2,3}", "/q/aa"]),
        (r"^/q/a??b$", ["/q/b", "/q/ab", "/q/aab"]),
        (r"^/q/a*?b+?$", ["/q/b", "/q/aaabbb", "/q/a"]),
        (r"^/q/(?:x|y)*z$", ["/q/z", "/q/xyyxz", "/q/xz", "/q/xaz"]),
        # ReDoS stress patterns (must finish quickly & match identically)
        (r"^(a+)+b$", ["/" + "a" * 35, "a" * 35 + "b", "a" * 35]),
        (r"^/(a|aa)+b$", ["/aaaaaaaaaaab", "/aaaaaaaaaaa"]),
    ]

    # Procedurally generate 180 additional diverse RE2 patterns x 5 paths = 900 more checks!
    rng = random.Random(20261231)
    prefixes = ["/api", "/v1", "/v2", "/svc", "/app", "/static", "/cdn", "/auth", "/edge", "/data"]
    atoms = [
        "[0-9]+", "[a-z]+", "[A-Z]{2,4}", "[a-z0-9_-]{2,6}", "[[:digit:]]{1,4}",
        "[[:xdigit:]]{2,6}", "[[:alpha:]]+", "[[:alnum:]]{3}", "[^/]+", r"\d{2,3}",
        r"\w+", "(foo|bar|baz)", "(?:x|y|z)+", "(?P<id>[0-9]{1,3})", "(?i:ok|err)",
        "a?b*", "v[1-3]", r"\Q.min.\E",
    ]
    samples_pool = [
        "0", "42", "123", "9999", "a", "abc", "ABC", "AbC", "deadbeef", "foo", "bar", "baz",
        "qux", "x", "xyz", "v1", "v2", "v4", "my_item-1", "ok", "OK", "ERR", ".min.", "a/b", "",
        "12345678", "hello_world", "TEST-99",
    ]
    generated = []
    for i in range(180):
        pref = rng.choice(prefixes)
        a1 = rng.choice(atoms)
        a2 = rng.choice(atoms)
        anchored = rng.choice([True, True, False])
        opt_tail = rng.choice(["", "(/.*)?", r"\.(json|html|js)", "/[[:digit:]]+"])
        pat = (f"^{pref}/{a1}/{a2}{opt_tail}$") if anchored else (f"{pref}/{a1}/{a2}")
        paths = []
        for _ in range(5):
            p1 = rng.choice(prefixes) if rng.random() < 0.25 else pref
            s1 = rng.choice(samples_pool)
            s2 = rng.choice(samples_pool)
            tail = rng.choice(["", "/extra", ".json", ".js", "/42", "/abc"])
            paths.append(f"{p1}/{s1}/{s2}{tail}")
        generated.append((pat, paths))

    return handcrafted + generated


def build_invalid_patterns():
    """Malformed RE2 patterns that BOTH veind and cloudflared MUST reject."""
    return [
        "[0-9",
        "(abc",
        "abc)",
        "*invalid",
        "+invalid",
        "?invalid",
        "[z-a]",
        "a{5,2}",
        "a**",
        "a++",
        "a???",
        "a{2}{3}",
        "a+{2}",
        "a{2}+",
        "^/items/[[:bogus:]]+$",
        "^/items/(?P<>a)$",
        "^/items/(?P<bad-name>a)$",
        r"^/items/\Z",
        r"^/items/\1",
        r"^/items/\q",
        r"^/items/[\b]",
        r"^/items/[\Qa-z\E]+$",
        r"^/items/[a-\d]+$",
        r"^/items/[a-[:digit:]]+$",
        r"^/items/(?=foo)$",
        r"^/items/(?!foo)$",
        r"^/items/(?-)$",
        r"^/items/(?i-)$",
        r"^/items/(?--i)a$",
        "^/items/\\",
        r"^/items/\x4$",
        r"^/items/\xZZ$",
        r"^/items/\x{}$",
        r"^/items/a{1001}$",
    ]


def build_multi_rule_routing_cases():
    """Realistic multi-rule precedence, wildcard hostname, port, query, and fragment tests."""
    yaml_cfg = """ingress:
  - hostname: api.example.com
    path: '^/v1/items/[[:digit:]]+$'
    service: http://127.0.0.1:10001
  - hostname: api.example.com
    path: '^/v1/(?P<res>users|orders)/[^/]+$'
    service: http://127.0.0.1:10002
  - hostname: api.example.com
    path: '(?i)^/healthz$'
    service: http://127.0.0.1:10003
  - hostname: api.example.com
    path: '^/v1(/.*)?$'
    service: http://127.0.0.1:10004
  - hostname: '*.example.com'
    path: '^/static/[a-z0-9_.-]+\\.(js|css|svg)$'
    service: http://127.0.0.1:10005
  - hostname: '*.example.com'
    service: http://127.0.0.1:10006
  - hostname: bare.org
    path: '^$'
    service: http://127.0.0.1:10007
  - hostname: bare.org
    path: '^/$'
    service: http://127.0.0.1:10008
  - service: http_status:404
"""
    urls = [
        "https://api.example.com/v1/items/42",
        "https://api.example.com/v1/items/42?expand=true",
        "https://api.example.com/v1/items/42#section",
        "https://api.example.com:443/v1/items/99",
        "https://api.example.com/v1/items/abc",
        "https://api.example.com/v1/users/alice",
        "https://api.example.com/v1/orders/ord-99",
        "https://api.example.com/v1/users/alice/profile",
        "https://api.example.com/HEALTHZ",
        "https://api.example.com/healthz",
        "https://api.example.com/healthz/deep",
        "https://api.example.com/v1",
        "https://api.example.com/v1/",
        "https://api.example.com/v10",
        "https://api.example.com/static/app.min.js",
        "https://cdn.example.com/static/logo_1.svg",
        "https://a.b.example.com/static/style.css",
        "https://a.b.example.com/other",
        "https://example.com/static/app.js",
        "https://example.com/",
        "https://bare.org",
        "https://bare.org?k=v",
        "https://bare.org#frag",
        "https://bare.org/",
        "https://bare.org/other",
        "https://unknown.test/v1/items/42",
    ]
    return yaml_cfg, urls


def main():
    ap = argparse.ArgumentParser(description="Differential ingress test: veind vs cloudflared")
    ap.add_argument("--veind", default="./dist/veind", help="Path to veind binary")
    ap.add_argument("--cloudflared", default=shutil.which("cloudflared") or "cloudflared", help="Path to cloudflared binary")
    ap.add_argument("--workers", type=int, default=8, help="Parallel worker threads")
    args = ap.parse_args()

    for label, path in [("veind", args.veind), ("cloudflared", args.cloudflared)]:
        if not os.path.isfile(path) or not os.access(path, os.X_OK):
            sys.exit(f"ERROR: {label} binary not found or not executable: {path}")

    t0 = time.monotonic()
    tmpdir = tempfile.mkdtemp(prefix="veind-diff-")
    try:
        pattern_matrix = build_pattern_test_matrix()

        # Pack all valid patterns into ONE YAML config using distinct per-pattern hostnames
        # `p0.diff.test`, `p1.diff.test`, ... so both binaries validate the full corpus at once
        # and each rule lookup isolates one exact pattern with zero cross-rule interference.
        lines = ["ingress:"]
        rule_tasks = []  # (cfg_path, url, label)
        for idx, (pat, paths) in enumerate(pattern_matrix):
            host = f"p{idx}.diff.test"
            port = 20000 + idx
            lines.append(f"  - hostname: {yaml_single_quote(host)}")
            lines.append(f"    path: {yaml_single_quote(pat)}")
            lines.append(f"    service: http://127.0.0.1:{port}")
            for path in paths:
                url = f"https://{host}{path}"
                rule_tasks.append((None, url, f"pat={pat!r} path={path!r}"))
        lines.append("  - service: http_status:404")
        corpus_cfg = os.path.join(tmpdir, "corpus.yml")
        with open(corpus_cfg, "w") as f:
            f.write("\n".join(lines) + "\n")

        # Validate full corpus config with both binaries first.
        cf_ok, cf_vout = run_validate_check(args.cloudflared, True, corpus_cfg)
        vd_ok, vd_vout = run_validate_check(args.veind, False, corpus_cfg)
        if not cf_ok or not vd_ok:
            print(f"FAIL corpus validate: cloudflared_ok={cf_ok} ({cf_vout}) veind_ok={vd_ok} ({vd_vout})")
            sys.exit(1)

        # Multi-rule precedence config
        multi_yaml, multi_urls = build_multi_rule_routing_cases()
        multi_cfg = os.path.join(tmpdir, "multi.yml")
        with open(multi_cfg, "w") as f:
            f.write(multi_yaml)

        all_rule_jobs = [(corpus_cfg, url, desc) for (_, url, desc) in rule_tasks]
        all_rule_jobs += [(multi_cfg, url, f"multi url={url}") for url in multi_urls]

        # Malformed regex validation jobs
        invalid_pats = build_invalid_patterns()
        invalid_jobs = []
        for idx, pat in enumerate(invalid_pats):
            p = os.path.join(tmpdir, f"invalid_{idx}.yml")
            with open(p, "w") as f:
                f.write(
                    "ingress:\n"
                    f"  - hostname: bad.test\n"
                    f"    path: {yaml_single_quote(pat)}\n"
                    "    service: http://127.0.0.1:8080\n"
                    "  - service: http_status:404\n"
                )
            invalid_jobs.append((p, pat))

        mismatches = []

        def check_one_rule(job):
            cfg, url, desc = job
            r_cf = run_rule_check(args.cloudflared, True, cfg, url)
            r_vd = run_rule_check(args.veind, False, cfg, url)
            if r_cf != r_vd:
                return f"RULE MISMATCH [{desc}]: cloudflared={r_cf} vs veind={r_vd}"
            return None

        def check_one_invalid(job):
            cfg, pat = job
            cf_valid, cf_msg = run_validate_check(args.cloudflared, True, cfg)
            vd_valid, vd_msg = run_validate_check(args.veind, False, cfg)
            if cf_valid or vd_valid:
                return f"INVALID-REGEX MISMATCH [pat={pat!r}]: cloudflared_valid={cf_valid} ({cf_msg}) vs veind_valid={vd_valid} ({vd_msg})"
            return None

        with concurrent.futures.ThreadPoolExecutor(max_workers=args.workers) as ex:
            for res in ex.map(check_one_rule, all_rule_jobs):
                if res:
                    mismatches.append(res)
            for res in ex.map(check_one_invalid, invalid_jobs):
                if res:
                    mismatches.append(res)

        elapsed = time.monotonic() - t0
        total_cases = len(all_rule_jobs) + len(invalid_jobs)
        n_patterns = len(pattern_matrix)

        print(f"Differential ingress suite: veind vs cloudflared")
        print(f"  Patterns tested      : {n_patterns} valid + {len(invalid_jobs)} malformed")
        print(f"  Rule lookups         : {len(all_rule_jobs)} ({len(rule_tasks)} single-pattern + {len(multi_urls)} multi-rule)")
        print(f"  Total comparisons    : {total_cases}")
        print(f"  Mismatches           : {len(mismatches)}")
        print(f"  Elapsed              : {elapsed:.2f}s")

        if mismatches:
            print("\nFirst 20 mismatches:")
            for m in mismatches[:20]:
                print("  -", m)
            sys.exit(1)

        print("PASS: 100% agreement between veind and official cloudflared!")
    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)


if __name__ == "__main__":
    main()
