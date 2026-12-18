#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Pure-CLT Swift incremental compilation driver for TroveMac.

Generates per-target `output-file-map.json` with collision-proof relative-path
slugs (`Views__ContentView.{o,d,swiftdeps}`), maintains a shared Clang SDK PCM
module cache (`modcache-<arch>-<sdkVer>`), prunes orphan build artifacts when
sources are removed or renamed, and enforces two-tier `cache-key.json`
invalidation:

1. `compile_key`: compiler version, SDK path/version, arch, minOS, mode,
   module name, optimization level, sorted compile flags/defines, and SHA-256
   of C-ABI headers (`CTroveFFI/include/{trove_ffi.h,module.modulemap}`).
   Mismatch wipes `<obj_dir>` and `<out_bin>` for a clean rebuild.
2. `link_key`: link mode (`dylib|static`), resolved FFI library path, actual
   FFI binary content SHA-256, and linker flags.
   Mismatch while `compile_key` matches deletes ONLY `<out_bin>`, allowing
   `swift-driver` to skip 100% of Swift compilations and execute an `ld`-only
   relink.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

_CACHE_SCHEMA_VERSION = 1
_ORPHAN_SUFFIXES = (
    ".o",
    ".d",
    ".swiftdeps",
    ".dia",
    ".swiftmodule",
    ".swiftdoc",
    ".swiftsourceinfo",
)
_PROTECTED_OBJ_FILES = frozenset({"master.swiftdeps", "master.priors"})
_SAFE_SLUG_RE = re.compile(r"[^A-Za-z0-9_.-]+")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        while True:
            chunk = fh.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def sha256_json(payload: Any) -> str:
    raw = json.dumps(payload, sort_keys=True, separators=(",", ":"), ensure_ascii=True).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


def sanitize_token(token: str) -> str:
    cleaned = _SAFE_SLUG_RE.sub("_", token.strip())
    return cleaned.strip("_") or "default"


def collect_swift_sources(source_dirs: list[Path], source_files: list[Path]) -> list[Path]:
    found: dict[str, Path] = {}
    for d in source_dirs:
        if not d.is_dir():
            raise FileNotFoundError(f"Swift source directory not found: {d}")
        for p in d.rglob("*.swift"):
            if p.is_file():
                resolved = p.resolve()
                found[resolved.as_posix()] = resolved
    for f in source_files:
        if not f.is_file():
            raise FileNotFoundError(f"Swift source file not found: {f}")
        resolved = f.resolve()
        found[resolved.as_posix()] = resolved
    if not found:
        raise ValueError("No .swift source files found")
    return [found[k] for k in sorted(found)]


def make_source_slugs(sources: list[Path], source_root: Path | None) -> dict[Path, str]:
    root_resolved = source_root.resolve() if source_root is not None else None
    raw_slugs: list[tuple[Path, str]] = []
    counts: dict[str, int] = {}

    for src in sources:
        rel_str: str
        if root_resolved is not None:
            try:
                rel = src.relative_to(root_resolved)
                parts = list(rel.parts)
                # Keep `Sources/TroveNative/Views/ContentView.swift` concise as `Views__ContentView`
                # while keeping `Verify/main.swift` distinct as `Verify__main`.
                if len(parts) >= 3 and parts[0] == "Sources" and parts[1] == "TroveNative":
                    parts = parts[2:]
                rel_str = "__".join(parts)
            except ValueError:
                rel_str = "__".join(src.parts[-3:])
        else:
            rel_str = "__".join(src.parts[-3:])

        if rel_str.endswith(".swift"):
            rel_str = rel_str[: -len(".swift")]
        slug = _SAFE_SLUG_RE.sub("_", rel_str).strip("_") or "source"
        if slug == "master":
            slug = "source__master"
        raw_slugs.append((src, slug))
        counts[slug] = counts.get(slug, 0) + 1

    result: dict[Path, str] = {}
    used: set[str] = set()
    for src, slug in raw_slugs:
        candidate = slug
        if counts[slug] > 1 or candidate in used:
            digest = hashlib.sha256(src.as_posix().encode("utf-8")).hexdigest()[:8]
            candidate = f"{slug}__{digest}"
        used.add(candidate)
        result[src] = candidate
    return result


def hash_c_headers(c_include_dir: Path | None, extra_headers: list[Path]) -> dict[str, str]:
    hashes: dict[str, str] = {}
    if c_include_dir is not None and c_include_dir.is_dir():
        inc_resolved = c_include_dir.resolve()
        for p in sorted(inc_resolved.rglob("*")):
            if p.is_file():
                rel = p.relative_to(inc_resolved).as_posix()
                hashes[f"include/{rel}"] = sha256_file(p)
    for hdr in sorted(extra_headers, key=lambda x: x.as_posix()):
        if hdr.is_file():
            resolved = hdr.resolve()
            hashes[f"extra/{resolved.as_posix()}"] = sha256_file(resolved)
    return hashes


def read_swiftc_version(swiftc: str) -> str:
    proc = subprocess.run([swiftc, "--version"], capture_output=True, text=True, check=True)
    return (proc.stdout or proc.stderr or "").strip()


def build_output_file_map(sources: list[Path], slugs: dict[Path, str], obj_dir: Path) -> dict[str, dict[str, str]]:
    ofm: dict[str, dict[str, str]] = {
        "": {
            "swift-dependencies": str(obj_dir / "master.swiftdeps"),
        }
    }
    for src in sources:
        slug = slugs[src]
        ofm[str(src)] = {
            "object": str(obj_dir / f"{slug}.o"),
            "dependencies": str(obj_dir / f"{slug}.d"),
            "swift-dependencies": str(obj_dir / f"{slug}.swiftdeps"),
        }
    return ofm


def prune_orphans(obj_dir: Path, slugs: dict[Path, str]) -> int:
    if not obj_dir.is_dir():
        return 0
    expected: set[str] = set(_PROTECTED_OBJ_FILES)
    for slug in slugs.values():
        expected.add(f"{slug}.o")
        expected.add(f"{slug}.d")
        expected.add(f"{slug}.swiftdeps")

    pruned = 0
    for entry in obj_dir.iterdir():
        if not entry.is_file() and not entry.is_symlink():
            continue
        name = entry.name
        if name in expected or name.endswith(".priors"):
            continue
        if any(name.endswith(sfx) for sfx in _ORPHAN_SUFFIXES):
            try:
                entry.unlink()
                pruned += 1
            except OSError:
                pass
    return pruned


def write_text_if_changed(path: Path, text: str) -> bool:
    if path.is_file():
        try:
            if path.read_text(encoding="utf-8") == text:
                return False
        except OSError:
            pass
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    tmp.write_text(text, encoding="utf-8")
    os.replace(tmp, path)
    return True


def write_json_atomic(path: Path, data: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    tmp.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def read_json_safe(path: Path) -> dict[str, Any]:
    if not path.is_file():
        return {}
    try:
        loaded = json.loads(path.read_text(encoding="utf-8"))
        return loaded if isinstance(loaded, dict) else {}
    except Exception:
        return {}


def compute_cache_keys(
    *,
    swiftc_version: str,
    sdk_path: str,
    sdk_ver: str,
    arch: str,
    min_os: str,
    mode: str,
    module_name: str,
    opt_level: str,
    defines: list[str],
    c_include_dir: Path | None,
    headers_sha256: dict[str, str],
    extra_compile_flags: list[str],
    link_mode: str,
    ffi_link_dir: Path,
    ffi_lib_path: Path | None,
    ffi_source_lib: Path | None,
    ffi_lib_name: str,
    hidden_ffi: bool,
    rpaths: list[str],
    frameworks: list[str],
    libs: list[str],
    no_deduplicate: bool,
    extra_link_flags: list[str],
) -> tuple[str, str, dict[str, Any]]:
    compile_payload = {
        "schema": _CACHE_SCHEMA_VERSION,
        "swiftc_version": swiftc_version,
        "sdk_path": sdk_path,
        "sdk_ver": sdk_ver,
        "arch": arch,
        "min_os": min_os,
        "mode": mode,
        "module_name": module_name,
        "opt_level": opt_level,
        "defines": sorted(set(defines)),
        "c_include_dir": str(c_include_dir.resolve()) if c_include_dir and c_include_dir.exists() else str(c_include_dir or ""),
        "headers_sha256": headers_sha256,
        "extra_compile_flags": sorted(extra_compile_flags),
    }

    resolved_ffi_path = os.path.realpath(ffi_lib_path) if ffi_lib_path else ""
    ffi_lib_hash = sha256_file(ffi_lib_path) if (ffi_lib_path and ffi_lib_path.is_file()) else ""
    resolved_src_path = os.path.realpath(ffi_source_lib) if ffi_source_lib else ""
    ffi_src_hash = sha256_file(ffi_source_lib) if (ffi_source_lib and ffi_source_lib.is_file()) else ""

    link_payload = {
        "schema": _CACHE_SCHEMA_VERSION,
        "link_mode": link_mode,
        "ffi_link_dir": str(ffi_link_dir.resolve()) if ffi_link_dir.exists() else str(ffi_link_dir),
        "ffi_lib_path": resolved_ffi_path,
        "ffi_lib_sha256": ffi_lib_hash,
        "ffi_source_lib": resolved_src_path,
        "ffi_source_sha256": ffi_src_hash,
        "ffi_lib_name": ffi_lib_name,
        "hidden_ffi": hidden_ffi,
        "rpaths": list(rpaths),
        "frameworks": sorted(set(frameworks)),
        "libs": sorted(set(libs)),
        "no_deduplicate": no_deduplicate,
        "extra_link_flags": list(extra_link_flags),
    }
    return sha256_json(compile_payload), sha256_json(link_payload), {
        "compile_payload": compile_payload,
        "link_payload": link_payload,
    }


def build_swiftc_command(
    *,
    swiftc: str,
    incremental: bool,
    opt_level: str,
    jobs: int,
    module_name: str,
    sdk_path: str,
    arch: str,
    min_os: str,
    mod_cache_dir: Path | None,
    ofm_path: Path | None,
    defines: list[str],
    c_include_dir: Path | None,
    ffi_link_dir: Path,
    ffi_lib_name: str,
    hidden_ffi: bool,
    rpaths: list[str],
    frameworks: list[str],
    libs: list[str],
    no_deduplicate: bool,
    extra_compile_flags: list[str],
    extra_link_flags: list[str],
    sources: list[Path],
    out_bin: Path,
    verbose: bool,
) -> list[str]:
    cmd: list[str] = [swiftc]
    if incremental:
        cmd.extend([
            "-incremental",
            "-enable-incremental-file-hashing",
            "-enable-batch-mode",
        ])
        if verbose:
            cmd.append("-driver-show-incremental")
    cmd.extend([
        opt_level,
        f"-j{jobs}",
        "-module-name",
        module_name,
        "-sdk",
        sdk_path,
        "-target",
        f"{arch}-apple-macos{min_os}",
    ])
    if incremental and mod_cache_dir is not None:
        cmd.extend(["-module-cache-path", str(mod_cache_dir)])
    if incremental and ofm_path is not None:
        cmd.extend(["-output-file-map", str(ofm_path)])
    for d in defines:
        cmd.append(f"-D{d}" if not d.startswith("-D") else d)
    if c_include_dir is not None:
        cmd.extend(["-I", str(c_include_dir)])
    cmd.extend(extra_compile_flags)

    cmd.extend(["-L", str(ffi_link_dir)])
    for lib in libs:
        cmd.append(f"-l{lib}" if not lib.startswith("-l") else lib)
    for fw in frameworks:
        cmd.extend(["-framework", fw])
    for rp in rpaths:
        cmd.extend(["-Xlinker", "-rpath", "-Xlinker", rp])
    if hidden_ffi:
        cmd.extend(["-Xlinker", f"-hidden-l{ffi_lib_name}"])
    else:
        cmd.append(f"-l{ffi_lib_name}")
    if no_deduplicate:
        cmd.extend(["-Xlinker", "-no_deduplicate"])
    cmd.extend(extra_link_flags)

    cmd.extend(str(s) for s in sources)
    cmd.extend(["-o", str(out_bin)])
    return cmd


def _normalize_flag_value_argv(argv: list[str]) -> list[str]:
    """Rewrite `--opt-level -Onone` / `--extra-*-flag -foo` to `--flag=val` so argparse accepts leading `-` values."""
    value_flags = frozenset({"--opt-level", "--extra-compile-flag", "--extra-link-flag"})
    out: list[str] = []
    i = 0
    while i < len(argv):
        tok = argv[i]
        if tok in value_flags and i + 1 < len(argv):
            out.append(f"{tok}={argv[i + 1]}")
            i += 2
        else:
            out.append(tok)
            i += 1
    return out


def parse_args(argv: list[str]) -> argparse.Namespace:
    ap = argparse.ArgumentParser(
        description="Pure-CLT Swift incremental compilation wrapper with two-tier cache invalidation"
    )
    ap.add_argument("--mode", required=True, help="Target mode slug (e.g. dev-app, dev-verify, opt-verify)")
    ap.add_argument("--arch", required=True, help="Target architecture (arm64 | x86_64)")
    ap.add_argument("--min-os", required=True, help="Minimum macOS deployment target (e.g. 15.0, 13.0)")
    ap.add_argument("--sdk-path", required=True, help="macOS SDK path from xcrun --show-sdk-path")
    ap.add_argument("--sdk-ver", required=True, help="macOS SDK version from xcrun --show-sdk-version")
    ap.add_argument("--module-name", required=True, help="Swift module name (e.g. TroveNative, TroveVerify)")
    ap.add_argument("--out", required=True, type=Path, help="Output executable path")
    ap.add_argument("--inc-root", required=True, type=Path, help="Incremental cache root (native/TroveMac/.build/inc)")
    ap.add_argument("--source-root", type=Path, default=None, help="Base directory for relative source slugs")
    ap.add_argument("--source-dir", action="append", default=[], type=Path, help="Directory of .swift sources (repeatable)")
    ap.add_argument("--source-file", action="append", default=[], type=Path, help="Individual .swift source file (repeatable)")
    ap.add_argument("--c-include-dir", type=Path, default=None, help="CTroveFFI include directory")
    ap.add_argument("--header", action="append", default=[], type=Path, help="Extra header file to hash into compile_key")
    ap.add_argument("--link-mode", required=True, choices=("dylib", "static"), help="FFI link mode")
    ap.add_argument("--ffi-link-dir", required=True, type=Path, help="Directory passed to -L for FFI library")
    ap.add_argument("--ffi-lib-path", type=Path, default=None, help="Resolved linked FFI library file (.dylib or .a)")
    ap.add_argument("--ffi-source-lib", type=Path, default=None, help="Original Rust source FFI binary for content hashing")
    ap.add_argument("--ffi-lib-name", default="trove_ffi", help="FFI library name (default: trove_ffi)")
    ap.add_argument("--hidden-ffi", action="store_true", help="Link FFI with -Xlinker -hidden-l<name>")
    ap.add_argument("--rpath", action="append", default=[], help="Linker rpath entry (repeatable)")
    ap.add_argument("--opt-level", default="-Onone", help="Swift optimization flag (default: -Onone; accepts Onone/-Onone/O/-O)")
    ap.add_argument("--jobs", type=int, default=4, help="Parallel swift-driver jobs (-jN)")
    ap.add_argument("--define", action="append", default=[], help="Conditional compilation define (repeatable)")
    ap.add_argument("--framework", action="append", default=[], help="Apple system framework name (repeatable)")
    ap.add_argument("--lib", action="append", default=[], help="System library name without -l (repeatable)")
    ap.add_argument("--extra-compile-flag", action="append", default=[], help="Extra compile flag hashed in compile_key")
    ap.add_argument("--extra-link-flag", action="append", default=[], help="Extra linker flag hashed in link_key")
    ap.add_argument("--allow-deduplicate", action="store_true", help="Omit -Xlinker -no_deduplicate")
    ap.add_argument("--no-incremental", action="store_true", help="Bypass incremental cache and run clean swiftc")
    ap.add_argument("--swiftc", default="swiftc", help="Path to swiftc binary")
    ap.add_argument("--verbose", action="store_true", help="Show incremental driver diagnostics")
    ap.add_argument("--dry-run", action="store_true", help="Prepare cache/map and print planned command without executing swiftc")
    ns = ap.parse_args(_normalize_flag_value_argv(argv))
    if ns.opt_level and not ns.opt_level.startswith("-"):
        ns.opt_level = f"-{ns.opt_level}"
    return ns


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    verbose = args.verbose or os.environ.get("TROVE_SWIFT_INC_VERBOSE", "0") == "1"
    incremental = (not args.no_incremental) and os.environ.get("TROVE_NO_INCREMENTAL", "0") != "1"
    no_deduplicate = not args.allow_deduplicate
    jobs = max(1, int(args.jobs))
    out_bin = args.out.resolve()
    out_bin.parent.mkdir(parents=True, exist_ok=True)

    sources = collect_swift_sources(args.source_dir, args.source_file)

    inc_root = args.inc_root.resolve()
    target_slug = f"{sanitize_token(args.arch)}-macos{sanitize_token(args.min_os)}-{sanitize_token(args.mode)}"
    target_dir = inc_root / target_slug
    obj_dir = target_dir / "obj"
    ofm_path = target_dir / "output-file-map.json"
    cache_key_path = target_dir / "cache-key.json"
    mod_cache_dir = inc_root / f"modcache-{sanitize_token(args.arch)}-{sanitize_token(args.sdk_ver)}"

    action = "clean-non-incremental"
    pruned_count = 0
    compile_key = ""
    link_key = ""

    if incremental:
        swiftc_ver = read_swiftc_version(args.swiftc)
        headers_sha = hash_c_headers(args.c_include_dir, args.header)
        compile_key, link_key, _meta = compute_cache_keys(
            swiftc_version=swiftc_ver,
            sdk_path=args.sdk_path,
            sdk_ver=args.sdk_ver,
            arch=args.arch,
            min_os=args.min_os,
            mode=args.mode,
            module_name=args.module_name,
            opt_level=args.opt_level,
            defines=args.define,
            c_include_dir=args.c_include_dir,
            headers_sha256=headers_sha,
            extra_compile_flags=args.extra_compile_flag,
            link_mode=args.link_mode,
            ffi_link_dir=args.ffi_link_dir,
            ffi_lib_path=args.ffi_lib_path,
            ffi_source_lib=args.ffi_source_lib,
            ffi_lib_name=args.ffi_lib_name,
            hidden_ffi=args.hidden_ffi,
            rpaths=args.rpath,
            frameworks=args.framework,
            libs=args.lib,
            no_deduplicate=no_deduplicate,
            extra_link_flags=args.extra_link_flag,
        )

        prev = read_json_safe(cache_key_path)
        prev_compile = prev.get("compile_key", "")
        prev_link = prev.get("link_key", "")
        prev_out_size = prev.get("out_bin_size")
        out_size_changed = (
            isinstance(prev_out_size, int)
            and out_bin.is_file()
            and out_bin.stat().st_size != prev_out_size
        )

        if prev_compile != compile_key or not obj_dir.is_dir():
            action = "compile-cache-reset" if prev_compile else "cold-incremental"
            print(
                f"==> [SwiftInc] {action} ({target_slug}, {len(sources)} files, -j{jobs})",
                flush=True,
            )
            if not args.dry_run:
                shutil.rmtree(obj_dir, ignore_errors=True)
                out_bin.unlink(missing_ok=True)
                ofm_path.unlink(missing_ok=True)
                obj_dir.mkdir(parents=True, exist_ok=True)
                write_json_atomic(
                    cache_key_path,
                    {
                        "schema": _CACHE_SCHEMA_VERSION,
                        "compile_key": compile_key,
                        "link_key": "",
                        "mode": args.mode,
                        "arch": args.arch,
                        "min_os": args.min_os,
                        "sdk_ver": args.sdk_ver,
                    },
                )
        elif prev_link != link_key or out_size_changed:
            action = "relink-only"
            reason = "output binary modified externally" if (prev_link == link_key and out_size_changed) else f"{args.link_mode} FFI updated"
            print(
                f"==> [SwiftInc] link_key changed ({reason}) -> ld-only relink ({target_slug})",
                flush=True,
            )
            if not args.dry_run:
                out_bin.unlink(missing_ok=True)
                write_json_atomic(
                    cache_key_path,
                    {
                        "schema": _CACHE_SCHEMA_VERSION,
                        "compile_key": compile_key,
                        "link_key": "",
                        "mode": args.mode,
                        "arch": args.arch,
                        "min_os": args.min_os,
                        "sdk_ver": args.sdk_ver,
                    },
                )
        else:
            action = "incremental-hit"
            print(
                f"==> [SwiftInc] incremental build ({target_slug}, {len(sources)} files, -j{jobs})",
                flush=True,
            )

        slugs = make_source_slugs(sources, args.source_root)
        ofm = build_output_file_map(sources, slugs, obj_dir)
        if not args.dry_run:
            obj_dir.mkdir(parents=True, exist_ok=True)
            mod_cache_dir.mkdir(parents=True, exist_ok=True)
            pruned_count = prune_orphans(obj_dir, slugs)
            if pruned_count > 0:
                print(f"==> [SwiftInc] pruned {pruned_count} orphan object/dep file(s) in {obj_dir}", flush=True)
            write_text_if_changed(ofm_path, json.dumps(ofm, indent=2, sort_keys=True) + "\n")
    else:
        print(
            f"==> [SwiftInc] --no-incremental active -> clean build ({target_slug}, {len(sources)} files, -j{jobs})",
            flush=True,
        )

    cmd = build_swiftc_command(
        swiftc=args.swiftc,
        incremental=incremental,
        opt_level=args.opt_level,
        jobs=jobs,
        module_name=args.module_name,
        sdk_path=args.sdk_path,
        arch=args.arch,
        min_os=args.min_os,
        mod_cache_dir=mod_cache_dir if incremental else None,
        ofm_path=ofm_path if incremental else None,
        defines=args.define,
        c_include_dir=args.c_include_dir,
        ffi_link_dir=args.ffi_link_dir,
        ffi_lib_name=args.ffi_lib_name,
        hidden_ffi=args.hidden_ffi,
        rpaths=args.rpath,
        frameworks=args.framework,
        libs=args.lib,
        no_deduplicate=no_deduplicate,
        extra_compile_flags=args.extra_compile_flag,
        extra_link_flags=args.extra_link_flag,
        sources=sources,
        out_bin=out_bin,
        verbose=verbose,
    )

    if args.dry_run:
        summary = {
            "action": action,
            "incremental": incremental,
            "target_dir": str(target_dir),
            "mod_cache_dir": str(mod_cache_dir),
            "ofm_path": str(ofm_path),
            "compile_key": compile_key,
            "link_key": link_key,
            "source_count": len(sources),
            "cmd_head": cmd[:20],
            "out_bin": str(out_bin),
        }
        print(json.dumps(summary, indent=2, sort_keys=True))
        return 0

    if verbose:
        print("==> [SwiftInc] exec:", " ".join(cmd[:24]), f"... ({len(sources)} sources)", flush=True)

    t0 = time.monotonic()
    proc = subprocess.run(cmd)
    elapsed = time.monotonic() - t0
    if proc.returncode != 0:
        return proc.returncode

    if incremental:
        write_json_atomic(
            cache_key_path,
            {
                "schema": _CACHE_SCHEMA_VERSION,
                "compile_key": compile_key,
                "link_key": link_key,
                "mode": args.mode,
                "arch": args.arch,
                "min_os": args.min_os,
                "sdk_ver": args.sdk_ver,
                "source_count": len(sources),
                "out_bin_size": out_bin.stat().st_size if out_bin.is_file() else 0,
                "updated_at": round(time.time(), 3),
            },
        )
    print(f"==> [SwiftInc] finished ({action}) in {elapsed:.2f}s -> {out_bin.name}", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
