#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Rust M0+M1+M2 correctness cross-check & benchmark suite (`bench_rust.py`).

Lazy-imports legacy Python helpers from `tools/bench_trove.py` & `src/` ONLY for
`--test` / `--bench`, so `--native` (`TroveVerify --scale-500k-stress`) runs with
zero frozen-stack coupling.
"""
from __future__ import annotations

import argparse
from contextlib import contextmanager
import http.client
import json
import os
import shutil
import statistics
import subprocess
import sys
import threading
import time
import urllib.parse
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
TOOLS_DIR, SRC_DIR = ROOT / "tools", ROOT / "src"

_CARGO_TARGET_ROOT = Path(os.environ["CARGO_TARGET_DIR"]) if os.environ.get("CARGO_TARGET_DIR") else (ROOT / "trove-rs" / "target")
RUST_TARGET = _CARGO_TARGET_ROOT / "release"
BENCH_BIN, SERVER_BIN, MCP_BIN, FFI_LIB, FFI_DYLIB = (
    RUST_TARGET / "trove-bench",
    RUST_TARGET / "trove-server",
    RUST_TARGET / "trove-mcp",
    RUST_TARGET / "libtrove_ffi.a",
    RUST_TARGET / "libtrove_ffi.dylib",
)
VERIFY_BIN = ROOT / "native" / "TroveMac" / ".build" / "release" / "TroveVerify"
NATIVE_APP = ROOT / "dist" / "TroveNative.app"
NATIVE_SOURCES_DIR = ROOT / "native" / "TroveMac" / "Sources" / "TroveNative"
NATIVE_VERIFY_DIR = ROOT / "native" / "TroveMac" / "Verify"
FFI_INCLUDE_DIR = ROOT / "trove-rs" / "crates" / "trove-ffi" / "include"
BUILD_NATIVE_SH = ROOT / "tools" / "build_native_mac_app.sh"

RUST_LOW_BETTER = (
    "cold_load_ms", "warm_load_ms", "apply_meta_p50_ms", "apply_meta_p95_ms",
    "query_default_ms", "query_text_ms", "query_filter_ms", "group_counts_ms",
    "group_date_ms", "dup_scan_ms", "rename_batch_ms", "http_library_ms",
    "http_items_ms", "http_assets_warm_ms", "http_concurrent_p95_ms", "rss_mb",
)

# Dotted metric paths matching `TroveVerify --scale-500k-stress` JSON output.
NATIVE_LOW_BETTER = (
    "open_500k_ms", "query_all_500k_ms", "count_only_ms",
    "v4_layout.compute_ms", "v4_layout.deep_spatial_query_ms",
    "rebind_delta.bind_500k_ms", "rebind_delta.p50_ms", "rebind_delta.p95_ms",
    "captions_slab.p50_ms", "captions_slab.p99_ms",
    "card_meta_slab.p50_ms", "card_meta_slab.p99_ms",
    "vec_index.build_and_compact_ms", "vec_index.rrf_p50_ms", "vec_index.rrf_p99_ms",
    "gpu_memory_governance.total_gpu_mb", "gpu_memory_governance.process_phys_footprint_mb",
    "render_120hz.p50_ms", "render_120hz.p99_ms",
)

NATIVE_BOOL_INVARIANTS = (
    "passed", "v4_layout.precision_ok", "taxonomy_v4.ok",
    "vec_index.planted_top1_hit", "gpu_memory_governance.budget_ok",
    "render_120hz.within_120hz_budget_p50",
    "cache_hit", "metal_available", "metal_layer_ok",
)


def _load_legacy(with_eagle: bool = False):
    for p in (TOOLS_DIR, SRC_DIR):
        if str(p) not in sys.path:
            sys.path.insert(0, str(p))
    import bench_trove as bt
    if not with_eagle:
        return bt
    import eagle_core as el
    import eagle_organize as eo
    import eagle_write as ew
    return bt, el, eo, ew


def _ensure_bins(*bins: Path) -> None:
    missing = [str(b) for b in bins if not b.is_file()]
    if missing:
        raise FileNotFoundError(
            "Missing compiled Rust release binaries: " + ", ".join(missing)
            + " (run `cd trove-rs && cargo build --release --workspace`)"
        )


def _reset_dir(path: Path) -> Path:
    if path.exists():
        shutil.rmtree(path, ignore_errors=True)
    path.mkdir(parents=True, exist_ok=True)
    return path


def _start_rust_server(lib_dir: Path, state_dir: Path, port: int, extra=()) -> subprocess.Popen[str]:
    proc = subprocess.Popen(
        [
            str(SERVER_BIN), str(lib_dir), "--host", "127.0.0.1", "--port", str(port),
            "--state-dir", str(state_dir), "--assets-dir", str(ROOT / "src" / "m1-viewer"),
            "--no-open", *extra,
        ],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, encoding="utf-8",
    )
    deadline = time.monotonic() + 10.0
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"trove-server exited prematurely: {proc.stderr.read()}")
        try:
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=1.0)
            c.request("GET", "/api/library")
            r = c.getresponse()
            r.read()
            c.close()
            if r.status == 200:
                return proc
        except OSError:
            time.sleep(0.03)
    proc.kill()
    raise RuntimeError("trove-server failed to become ready in 10s")


@contextmanager
def _running_rust_server(bt, lib_dir: Path, state_dir: Path, extra=("--quiet",)):
    port = bt._free_port()
    proc = _start_rust_server(lib_dir, state_dir, port, extra=extra)
    try:
        yield port, proc
        c = http.client.HTTPConnection("127.0.0.1", port, timeout=5.0)
        try:
            assert bt._http_req(c, "POST", "/api/shutdown", b"{}")[0] == 200
        finally:
            c.close()
        assert proc.wait(timeout=5.0) == 0
    finally:
        if proc.poll() is None:
            proc.kill()


def _run_mcp_stdio(lib_dir: Path, reqs: list[dict[str, Any]], allow_write: bool = False) -> list[dict[str, Any]]:
    cmd = [str(MCP_BIN), "--lib", str(lib_dir)] + (["--allow-write"] if allow_write else [])
    res = subprocess.run(
        cmd,
        input="\n".join(json.dumps(r) for r in reqs) + "\n",
        capture_output=True, text=True, encoding="utf-8", timeout=15,
    )
    assert res.returncode == 0, res.stderr
    return [json.loads(ln) for ln in res.stdout.strip().splitlines() if ln.strip()]


def run_tests(tmp_root: Path, n_items: int = 1000) -> None:
    _ensure_bins(BENCH_BIN, SERVER_BIN, MCP_BIN)
    bt, el, eo, ew = _load_legacy(with_eagle=True)

    test_dir = _reset_dir(tmp_root / f"rust_test_{n_items}")
    lib_dir = test_dir / "RustTest.library"
    print(f"[test] building synthetic library ({n_items} items) at {lib_dir}...")
    bt.build_synthetic_library(lib_dir, n_items)
    jdir, state_dir = lib_dir.parent / "m2-journal", test_dir / "state"

    py_lib = el.Library(lib_dir)
    py_q_rows, py_q_tot = py_lib.query(q="tag:tag02 landscape", sort="btime_desc", offset=0, limit=500)
    conds = [{"rules": [{"property": "rating", "method": "contain", "value": "3"}, {"property": "type", "method": "equal", "value": "image"}], "match": "AND"}]
    py_c_rows, py_c_tot = py_lib.query(conditions=conds, offset=0, limit=500)

    with _running_rust_server(bt, lib_dir, state_dir) as (port, _proc):
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10.0)
        try:
            for ep in ("/", "/assets/grid.js", "/api/library", "/api/items?limit=20", "/api/capabilities",
                       "/api/actions", "/api/folders", "/api/smartfolders", "/api/tags", "/api/missing", "/api/trash"):
                assert bt._http_req(conn, "GET", ep)[0] == 200, f"GET {ep} failed"

            st_act, _, ba = bt._http_req(conn, "GET", "/api/actions")
            assert st_act == 200 and len(json.loads(ba)["data"]["actions"]) >= 26

            st_hd, _, b_hd = bt._http_req(conn, "HEAD", "/api/library")
            assert st_hd == 200 and not b_hd
            for ep in ("/assets/grid.js", "/api/library", "/api/items?limit=20"):
                st1, h1, _ = bt._http_req(conn, "GET", ep)
                et = h1.get("etag")
                assert st1 == 200 and et
                st304, _, b304 = bt._http_req(conn, "GET", ep, headers={"If-None-Match": et})
                assert st304 == 304 and not b304

            assert bt._http_req(conn, "GET", "/api/fs?path=" + urllib.parse.quote(str(test_dir)))[0] == 200
            assert bt._http_req(conn, "GET", "/api/fs?path=" + urllib.parse.quote("/etc"))[0] == 403
            assert bt._http_req(conn, "GET", "/assets/../server.py")[0] == 400

            st_r, _, br = bt._http_req(conn, "GET", "/file/ITM00000000", headers={"Range": "bytes=0-15"})
            assert st_r == 206 and len(br) == 16
            assert bt._http_req(conn, "GET", "/file/ITM00000000", headers={"Range": "bytes=9999999-"})[0] == 416
            st_th, _, b_th = bt._http_req(conn, "GET", "/thumb/ITM00000000?w=160")
            assert st_th == 200 and len(b_th) > 20

            for label, ep, exp_tot, exp_rows in (
                ("q", "/api/items?q=" + urllib.parse.quote("tag:tag02 landscape") + "&limit=500", py_q_tot, py_q_rows),
                ("cond", "/api/items?conditions=" + urllib.parse.quote(json.dumps(conds)) + "&limit=500", py_c_tot, py_c_rows),
            ):
                resp = json.loads(bt._http_req(conn, "GET", ep)[2])
                assert resp.get("status") == "success", f"{label} failed: {resp}"
                data = resp["data"]
                assert data["total"] == exp_tot and [r["id"] for r in data["items"]] == [r["_id"] for r in exp_rows]
            print("  [ok] Rust <-> Python query & condition parity verified")

            for dry, exp_ok in ((True, True), (False, False)):
                st, _, body = bt._http_req(conn, "POST", "/api/action", json.dumps({"action": "folder.create", "params": {"name": "RustFolder"}, "dryRun": dry}).encode())
                assert st == 200
                payload = json.loads(body)["data"]
                if exp_ok:
                    assert payload["dry_run"] is True
                else:
                    fid = payload["result"]["id"]
            assert any(f["id"] == fid for f in el.Library(lib_dir).flat_folders())
            ew.undo(lib_dir, journal_dir=jdir, force=True)
            assert not any(f["id"] == fid for f in el.Library(lib_dir).flat_folders())

            pf_id = eo.folder_create(lib_dir, "PyFolder", journal_dir=jdir, force=True)["result"]["id"]
            assert bt._http_req(conn, "POST", "/api/undo", b"{}")[0] == 200
            assert not any(f["id"] == pf_id for f in el.Library(lib_dir).flat_folders())
            print("  [ok] Rust <-> Python bidirectional journal & undo parity verified")
        finally:
            conn.close()
    print("  [ok] trove-server HTTP tests passed")

    ro_lines = _run_mcp_stdio(lib_dir, [
        {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05"}},
        {"jsonrpc": "2.0", "method": "notifications/initialized"},
        {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}},
        {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "library_info", "arguments": {}}},
        {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "search_items", "arguments": {"q": "tag:tag01", "limit": 5}}},
    ])
    assert len(ro_lines) == 4 and all("result" in x for x in ro_lines)
    assert any(t["name"] == "search_items" for t in ro_lines[1]["result"]["tools"])

    rw_lines = _run_mcp_stdio(lib_dir, [
        {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "folder_create", "arguments": {"name": "McpFld"}}},
        {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "folder_create", "arguments": {"name": "McpFld", "dry_run": False, "force": True}}},
        {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "undo", "arguments": {"dry_run": False}}},
    ], allow_write=True)
    assert len(rw_lines) == 3 and not rw_lines[1]["result"]["isError"] and not rw_lines[2]["result"]["isError"]
    print("  [ok] trove-mcp stdio JSON-RPC (RO + RW) tests passed\n[test] ALL RUST M0+M1 TESTS PASSED")


def run_bench(tmp_root: Path, n_items: int) -> dict[str, Any]:
    _ensure_bins(BENCH_BIN, SERVER_BIN)
    bt = _load_legacy(with_eagle=False)

    bench_dir = _reset_dir(tmp_root / f"rust_bench_{n_items}")
    lib_dir = bench_dir / "Bench.library"
    info = bt.build_synthetic_library(lib_dir, n_items)

    core_res = subprocess.run([str(BENCH_BIN), "--lib", str(lib_dir), "--cache", str(bench_dir / "rcache")], capture_output=True, text=True, encoding="utf-8", timeout=180)
    if core_res.returncode != 0:
        raise RuntimeError(f"trove-bench failed: {core_res.stderr}")
    metrics = json.loads(core_res.stdout)

    with _running_rust_server(bt, lib_dir, bench_dir / "http_state") as (port, proc):
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10.0)
        try:
            bt._http_req(conn, "GET", "/api/library")
            http_library_ms = bt._median_ms(lambda: bt._http_req(conn, "GET", "/api/library"), rounds=10)

            bt._http_req(conn, "GET", "/api/items?limit=20000")
            items_bytes, items_times = 0, []
            for _ in range(10):
                t0 = time.perf_counter()
                st, _, body = bt._http_req(conn, "GET", "/api/items?limit=20000")
                assert st == 200
                items_bytes = len(body)
                items_times.append((time.perf_counter() - t0) * 1000.0)
            http_items_ms = round(statistics.median(items_times), 3)

            asset_paths = ["/assets/main.js", "/assets/grid.js", "/assets/atlas.js", "/assets/panels.css"]
            etags = {ap: h["etag"] for ap in asset_paths for st, h, _ in [bt._http_req(conn, "GET", ap)] if st == 200 and "etag" in h}
            asset_rounds = []
            for _ in range(10):
                t0 = time.perf_counter()
                for ap in asset_paths:
                    assert bt._http_req(conn, "GET", ap, headers={"If-None-Match": etags[ap]} if ap in etags else {})[0] in (200, 304)
                asset_rounds.append((time.perf_counter() - t0) * 1000.0)
            http_assets_warm_ms = round(statistics.median(asset_rounds), 3)

            tids = info["thumb_ids"][:200]
            for tid in tids:
                bt._http_req(conn, "GET", f"/thumb/{tid}?w=160")
            t0 = time.perf_counter()
            for tid in tids:
                assert bt._http_req(conn, "GET", f"/thumb/{tid}?w=160")[0] == 200
            http_thumb_rps = round(len(tids) / max(time.perf_counter() - t0, 1e-6), 1)
        finally:
            conn.close()

        all_lat: list[float] = []
        lat_lock = threading.Lock()
        mix_urls = ("/api/library", "/api/items?limit=120", f"/thumb/{info['thumb_ids'][0]}?w=160", f"/api/item/{info['sample_ids'][0]}")

        def worker(tid_idx: int) -> None:
            local = []
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=10.0)
            try:
                for step in range(25):
                    t0 = time.perf_counter()
                    assert bt._http_req(c, "GET", mix_urls[(tid_idx + step) % len(mix_urls)])[0] == 200
                    local.append((time.perf_counter() - t0) * 1000.0)
            finally:
                c.close()
            with lat_lock:
                all_lat.extend(local)

        threads = [threading.Thread(target=worker, args=(i,)) for i in range(8)]
        for th in threads:
            th.start()
        for th in threads:
            th.join()
        http_concurrent_p95_ms = bt._pct(all_lat, 0.95)
        rss_mb = bt._proc_rss_mb(proc.pid)

    metrics.update({
        "http_library_ms": http_library_ms,
        "http_items_ms": http_items_ms,
        "http_items_bytes": items_bytes,
        "http_assets_warm_ms": http_assets_warm_ms,
        "http_thumb_rps": http_thumb_rps,
        "http_concurrent_p95_ms": http_concurrent_p95_ms,
        "rss_mb": rss_mb,
    })
    return metrics


def _lookup_metric(data: dict[str, Any], key: str) -> Any:
    if key in data:
        return data[key]
    cur: Any = data
    for part in key.split("."):
        if not isinstance(cur, dict) or part not in cur:
            return None
        cur = cur[part]
    return cur


def _compare_metrics_table(
    title: str,
    base: dict[str, Any],
    cur: dict[str, Any],
    low_keys: tuple[str, ...] | list[str],
    *,
    base_col: str = "baseline",
    cur_col: str = "current",
    show_delta: bool = True,
    low_factor: float = 1.15,
    low_abs_floor: float = 0.5,
    rss_abs_floor: float = 5.0,
    high_keys: tuple[tuple[str, float, str], ...] = (),
    info_int_keys: tuple[str, ...] = (),
    pre_messages: tuple[str, ...] | list[str] = (),
) -> bool:
    print(f"\n{title}")
    for msg in pre_messages:
        print(msg)
    nw = max(26, *(len(k) for k in low_keys)) + 2
    hdr = f"  {'metric':<{nw}} {base_col:>10} {cur_col:>10} {'delta':>10} {'ratio':>8}  status" if show_delta else f"  {'metric':<{nw}} {base_col:>10} {cur_col:>10} {'speedup':>10}  status"
    print(hdr)
    print("  " + "-" * (len(hdr) - 2))

    ok_all = True
    for k in low_keys:
        bv, cv = _lookup_metric(base, k), _lookup_metric(cur, k)
        if bv is None or cv is None:
            continue
        b, c = float(bv), float(cv)
        delta, ratio = c - b, (b / c if c > 0 else (1.0 if b == 0 else 999.0))
        if show_delta:
            reg = (c > b * low_factor and delta > rss_abs_floor) if k.endswith("_mb") else (c > b * low_factor and c > low_abs_floor)
            st = "REGRESS" if reg else ("FASTER" if c < b else "PARITY")
            print(f"  {k:<{nw}} {b:>10.3f} {c:>10.3f} {delta:>+10.3f} {ratio:>7.2f}x  {st}")
        else:
            reg = c > b * low_factor and delta > low_abs_floor
            st = "REGRESS" if reg else ("FASTER" if c <= b else "PARITY")
            print(f"  {k:<{nw}} {b:>10.3f} {c:>10.3f} {ratio:>9.2f}x  {st}")
        ok_all = ok_all and not reg

    for k, min_factor, fmt in high_keys:
        bv, cv = _lookup_metric(base, k), _lookup_metric(cur, k)
        if bv is None or cv is None:
            continue
        b, c = float(bv), float(cv)
        ratio, reg = (c / b if b > 0 else 999.0), (c < b * min_factor)
        ok_all = ok_all and not reg
        st = "REGRESS" if reg else ("FASTER" if c > b else "PARITY")
        row = f"  {k:<{nw}} {b:>10{fmt}} {c:>10{fmt}} " + (f"{c - b:>+10{fmt}} {ratio:>7.2f}x  {st}" if show_delta else f"{ratio:>9.2f}x  {st}")
        print(row)

    for k in info_int_keys:
        bv, cv = _lookup_metric(base, k), _lookup_metric(cur, k)
        if bv is not None and cv is not None:
            bi, ci = int(bv), int(cv)
            print(f"  {k:<{nw}} {bi:>10d} {ci:>10d}" + (f" {ci - bi:>+10d}" if show_delta else ""))
    return ok_all


def compare_vs_python(cur: dict[str, Any], base_path: Path) -> bool:
    raw = json.loads(base_path.read_text(encoding="utf-8"))
    return _compare_metrics_table(
        f"[compare] Rust vs Python baseline ({base_path.name}, items={cur['items']}):",
        raw.get("metrics", raw), cur, RUST_LOW_BETTER,
        base_col="python", cur_col="rust", show_delta=False, low_factor=1.05, low_abs_floor=0.02,
        high_keys=(("http_thumb_rps", 0.95, ".1f"),), info_int_keys=("http_items_bytes",),
    )


def compare_vs_rust(cur: dict[str, Any], base_path: Path) -> bool:
    raw = json.loads(base_path.read_text(encoding="utf-8"))
    base = raw.get("metrics", raw)
    if base.get("items") != cur.get("items"):
        print(f"[compare-rust] WARNING: item count mismatch (baseline={base.get('items')} vs current={cur.get('items')})", file=sys.stderr)
    return _compare_metrics_table(
        f"[compare-rust] Rust vs {base_path.name} (items={cur['items']}):",
        base, cur, RUST_LOW_BETTER, high_keys=(("http_thumb_rps", 0.85, ".1f"),), info_int_keys=("http_items_bytes",),
    )


def compare_native(cur: dict[str, Any], base_path: Path) -> bool:
    base = json.loads(base_path.read_text(encoding="utf-8"))
    keys = [k for k in sorted(cur.keys(), key=lambda s: int(s) if s.isdigit() else 0) if k in base]
    if not keys:
        raise ValueError(f"No overlapping dataset sizes between current ({list(cur.keys())}) and {base_path}")
    ok_all = True
    for size_key in keys:
        b_sec, c_sec = base[size_key], cur[size_key]
        inv_msgs = [
            f"  [REGRESS] invariant {flag}: True -> False"
            for flag in NATIVE_BOOL_INVARIANTS
            if _lookup_metric(b_sec, flag) is True and _lookup_metric(c_sec, flag) is False
        ]
        leaks = _lookup_metric(c_sec, "vec_index.scope_leaks")
        if isinstance(leaks, int) and leaks > 0:
            inv_msgs.append(f"  [REGRESS] invariant vec_index.scope_leaks: {leaks} > 0")
        ordered = list(NATIVE_LOW_BETTER) + [k for k in sorted(c_sec) if k.endswith("_ms") and k not in NATIVE_LOW_BETTER and k in b_sec]
        table_ok = _compare_metrics_table(
            f"[compare-native] TroveNative vs {base_path.name} (items={size_key}):",
            b_sec, c_sec, ordered, high_keys=(("non_bg_pixel_ratio", 0.90, ".3f"),), pre_messages=inv_msgs,
        )
        ok_all = ok_all and not inv_msgs and table_ok
    return ok_all


def _latest_mtime(paths: list[Path]) -> float:
    newest = 0.0
    for p in paths:
        if not p.exists():
            continue
        for child in ([p] if p.is_file() else p.rglob("*.swift")):
            try:
                newest = max(newest, child.stat().st_mtime)
            except OSError:
                pass
    return newest


def _ensure_verify_bin() -> Path:
    reason: str | None = None
    present_ffi = [p for p in (FFI_DYLIB, FFI_LIB) if p.is_file()]
    if not VERIFY_BIN.is_file():
        reason = "missing"
    elif not present_ffi:
        reason = "libtrove_ffi.{dylib,a} missing"
    elif _latest_mtime([NATIVE_SOURCES_DIR, NATIVE_VERIFY_DIR, *present_ffi, FFI_INCLUDE_DIR / "trove_ffi.h", FFI_INCLUDE_DIR / "module.modulemap"]) > VERIFY_BIN.stat().st_mtime:
        reason = "stale vs Sources/TroveNative, Verify, or libtrove_ffi"
    if reason is not None:
        print(f"[native] auto-building {VERIFY_BIN.relative_to(ROOT)} ({reason})...", flush=True)
        subprocess.run(["sh", str(BUILD_NATIVE_SH), "--verify-only"], check=True)
    if not VERIFY_BIN.is_file():
        raise FileNotFoundError(f"Missing native verify binary: {VERIFY_BIN}")
    return VERIFY_BIN


def _report_native_bundle_size() -> None:
    if not NATIVE_APP.is_dir():
        return
    total = sum(p.stat().st_size for p in NATIVE_APP.rglob("*") if p.is_file() and not p.is_symlink())
    app_bin = NATIVE_APP / "Contents" / "MacOS" / "TroveNative"
    bin_bytes = app_bin.stat().st_size if app_bin.is_file() else 0
    print(f"[native] {NATIVE_APP.relative_to(ROOT)} bundle: {total / 1048576:.2f} MiB ({total:,} B; binary {bin_bytes / 1048576:.2f} MiB)")


def run_native_probe(tmp_root: Path) -> dict[str, Any]:
    verify_bin = _ensure_verify_bin()
    _report_native_bundle_size()
    results: dict[str, Any] = {}
    for n in (5000, 20000):
        out_json = tmp_root / f"native_scale_{n}.json"
        print(f"[native] running TroveVerify --scale-500k-stress --items {n}...")
        proc = subprocess.run([str(verify_bin), "--scale-500k-stress", "--items", str(n), "--out", str(out_json)], capture_output=True, text=True, encoding="utf-8", timeout=180)
        if proc.returncode != 0 or not out_json.is_file():
            raise RuntimeError(f"TroveVerify --scale-500k-stress ({n}) failed: {proc.stderr}\n{proc.stdout}")
        results[str(n)] = json.loads(out_json.read_text(encoding="utf-8"))
        print(f"  [native {n}] passed={results[str(n)].get('passed')}")
    return results


def _write_json(path: Path, data: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="Trove Rust M0+M1+M2 verification and benchmark suite")
    ap.add_argument("--test", action="store_true")
    ap.add_argument("--bench", action="store_true")
    ap.add_argument("--native", action="store_true")
    ap.add_argument("--items", type=int, default=5000)
    ap.add_argument("--compare-py", default=None)
    ap.add_argument("--compare-rust", default=None)
    ap.add_argument("--compare-native", default=None)
    ap.add_argument("--save-native", default=None)
    ap.add_argument("--out", default=None)
    args = ap.parse_args(argv)
    if not (args.test or args.bench or args.native):
        ap.print_help()
        return 2

    tmp_root = ROOT / "work" / "bench_tmp"
    tmp_root.mkdir(parents=True, exist_ok=True)
    ok = True
    try:
        if args.test:
            run_tests(tmp_root, min(args.items, 1000))
        if args.bench:
            m = run_bench(tmp_root, args.items)
            print(json.dumps(m, ensure_ascii=False, indent=2))
            if args.out:
                _write_json(Path(args.out), m)
            if args.compare_py and not compare_vs_python(m, Path(args.compare_py)):
                print("[compare] REGRESSION DETECTED vs Python baseline!", file=sys.stderr)
                ok = False
            if args.compare_rust and not compare_vs_rust(m, Path(args.compare_rust)):
                print("[compare-rust] REGRESSION DETECTED vs Rust baseline!", file=sys.stderr)
                ok = False
        elif args.compare_py or args.compare_rust:
            print("[warn] --compare-py/--compare-rust require --bench", file=sys.stderr)
        if args.native:
            nm = run_native_probe(tmp_root)
            if args.save_native:
                _write_json(Path(args.save_native), nm)
            elif args.out and not args.bench:
                _write_json(Path(args.out), nm)
            if args.compare_native and not compare_native(nm, Path(args.compare_native)):
                print("[compare-native] REGRESSION DETECTED vs Native baseline!", file=sys.stderr)
                ok = False
        elif args.compare_native or args.save_native:
            print("[warn] --compare-native/--save-native require --native", file=sys.stderr)
    finally:
        shutil.rmtree(tmp_root, ignore_errors=True)
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
