#!/usr/bin/env python3
"""Static Metal Shader (MSL) pre-flight validator for Trove.

Pure Python >= 3.10 stdlib + a tiny Swift/Metal CLI (`tools/trove_msl_check.swift`)
compiled once into `native/TroveMac/.build/tools/trove-msl-check`.

Features:
- Linux & no-GPU safe: prints `[Metal][SKIP] ...` and exits 0 on non-Darwin hosts
  or headless macOS environments where `MTLCreateSystemDefaultDevice()` returns nil.
- Extracts all 12 static inline MSL shaders, resolves all 5 shared MSL fragments,
  and synthesizes canonical `MetalShaderSandboxView` wrapper canaries directly from
  `Sources/TroveNative/**/*.swift`.
- Validates BOTH Metal v3.0 (Tier-2 bindless) and v2.4 (Tier-1 Legacy Intel) for
  `MetalWallShaders.swift`, plus all required `makeFunction(name:)` entrypoints (79).
- Maps every `program_source:<line>:<col>` Metal compiler diagnostic back to the
  exact `Sources/TroveNative/<file>.swift:<line>:<col>` (including inside interpolated
  shared MSL fragments!).
- Content-addressed SHA-256 cache in `native/TroveMac/.build/tools/msl_cache.json`
  for ~20-40 ms cached skip; pass `--no-cache` to force a full GPU pass.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import time
from dataclasses import dataclass
from typing import Dict, List, Optional, Tuple


REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
DEFAULT_SOURCE_ROOT = REPO_ROOT / "native" / "TroveMac" / "Sources" / "TroveNative"
TOOL_SWIFT = REPO_ROOT / "tools" / "trove_msl_check.swift"
BUILD_TOOLS_DIR = REPO_ROOT / "native" / "TroveMac" / ".build" / "tools"
CHECKER_BIN = BUILD_TOOLS_DIR / "trove-msl-check"
CACHE_FILE = BUILD_TOOLS_DIR / "msl_cache.json"
CACHE_SCHEMA_VERSION = 1

INTERP_LINE_RE = re.compile(r"^([ \t]*)\\\(([^)]+)\)[ \t]*$")
MSL_DIAG_RE = re.compile(r"program_source:(\d+)(?::(\d+))?:")

# MappedLine = (text, rel_swift_path, swift_line_1based)
MappedLine = Tuple[str, str, int]


@dataclass(frozen=True)
class SharedFragmentSpec:
    keys: Tuple[str, ...]
    rel_path: str
    anchor: str


@dataclass(frozen=True)
class StaticShaderSpec:
    shader_id: str
    rel_path: str
    anchor: str
    language_version: str  # "3.0", "2.4", "default"
    required_functions: Tuple[str, ...]


@dataclass(frozen=True)
class ResolvedShader:
    shader_id: str
    rel_path: str
    start_line: int
    language_version: str
    required_functions: Tuple[str, ...]
    source: str
    line_map: Tuple[Tuple[str, int], ...]  # 0-based index -> (rel_swift_path, swift_line_1based)
    sha256: str


SHARED_FRAGMENTS: Tuple[SharedFragmentSpec, ...] = (
    SharedFragmentSpec(
        keys=("RenderColorSpace.mslColorScienceHelpers",),
        rel_path="Render/RenderColorSpace.swift",
        anchor="static let mslColorScienceHelpers",
    ),
    SharedFragmentSpec(
        keys=("MetalScopeEngine.elZoneMSL",),
        rel_path="Render/MetalScopeEngine.swift",
        anchor="static let elZoneMSL",
    ),
    SharedFragmentSpec(
        keys=("ColorSyncSoftProofEngine.ciede2000AndProofMSL",),
        rel_path="Render/ColorSyncSoftProofEngine.swift",
        anchor="static let ciede2000AndProofMSL",
    ),
    SharedFragmentSpec(
        keys=("LutWallRenderer.tetrahedralAndLogMSL", "Self.tetrahedralAndLogMSL"),
        rel_path="Render/LutWallRenderer.swift",
        anchor="static let tetrahedralAndLogMSL",
    ),
    SharedFragmentSpec(
        keys=("TroveStageMetalHelpers.fullscreenQuadVertexMSL",),
        rel_path="Views/Stages/StageSharedPrimitives.swift",
        anchor="static let fullscreenQuadVertexMSL",
    ),
)

WALL_BASE_FUNCTIONS: Tuple[str, ...] = (
    "troveCardShadowVertex",
    "troveCardShadowFragment",
    "troveCardVertexInstanced",
    "troveCardFragmentAtlasInstanced",
    "troveMicroVertexInstanced",
    "troveMicroFragmentAtlasInstanced",
    "troveMicroOpaqueVertexInstanced",
    "troveMicroOpaqueFragmentAtlasInstanced",
    "troveCardVertexSingle",
    "troveCardFragmentSingle",
    "troveOverlayShapeVertex",
    "troveOverlayShapeFragment",
    "troveOverlayTextVertex",
    "troveOverlayTextFragment",
    "troveMarqueeVertex",
    "troveMarqueeFragment",
    "troveZoomCompositeVertex",
    "troveZoomCompositeFragment",
)

WALL_BINDLESS_FUNCTIONS: Tuple[str, ...] = (
    "troveCardFragmentBindless",
    "troveMicroFragmentBindless",
    "troveMicroOpaqueFragmentBindless",
)

STATIC_SHADERS: Tuple[StaticShaderSpec, ...] = (
    StaticShaderSpec(
        shader_id="MetalWallShaders:v3.0",
        rel_path="Render/MetalWallShaders.swift",
        anchor="let kMetalWallShaderSource",
        language_version="3.0",
        required_functions=WALL_BASE_FUNCTIONS + WALL_BINDLESS_FUNCTIONS,
    ),
    StaticShaderSpec(
        shader_id="MetalWallShaders:v2.4",
        rel_path="Render/MetalWallShaders.swift",
        anchor="let kMetalWallShaderSource",
        language_version="2.4",
        required_functions=WALL_BASE_FUNCTIONS,
    ),
    StaticShaderSpec(
        shader_id="MetalMediaStageView",
        rel_path="Render/MetalStageShaders.swift",
        anchor="let kMetalMediaStageShaderSource",
        language_version="2.4",
        required_functions=(
            "troveStageBackdropVertex",
            "troveStageBackdropFragment",
            "troveStageImageVertex",
            "troveStageImageFragment",
            "troveStageHistogramKernel",
            "troveOpticalProbeKernel",
        ),
    ),
    StaticShaderSpec(
        shader_id="LutWallRenderer",
        rel_path="Render/LutWallRenderer.swift",
        anchor="let msl =",
        language_version="default",
        required_functions=(
            "tile_vs",
            "tile_fs_p3",
            "tile_fs_srgb_export",
        ),
    ),
    StaticShaderSpec(
        shader_id="MetalScopeEngine",
        rel_path="Render/MetalScopeEngine.swift",
        anchor="static let mslSource",
        language_version="2.4",
        required_functions=(
            "trove_stage_quad_vs",
            "troveScopeClearKernel",
            "troveScopeAccumulate2DKernel",
            "troveScopeAccumulateLUTKernel",
            "troveScopeResolveFragment",
        ),
    ),
    StaticShaderSpec(
        shader_id="MetalAtlasHostView",
        rel_path="Render/MetalAtlasHostView.swift",
        anchor="let kMetalAtlasShaderSource",
        language_version="2.4",
        required_functions=(
            "troveAtlasDotGridVertex",
            "troveAtlasDotGridFragment",
            "troveAtlasBgShapeVertex",
            "troveAtlasBgShapeFragment",
            "troveAtlasBgTextVertex",
            "troveAtlasBgTextFragment",
            "troveAtlasRibbonVertex",
            "troveAtlasRibbonFragment",
        ),
    ),
    StaticShaderSpec(
        shader_id="MotionVideoStageView",
        rel_path="Views/Stages/MotionVideoStageView.swift",
        anchor="static let mslSource",
        language_version="default",
        required_functions=(
            "trove_stage_quad_vs",
            "motion_fs",
        ),
    ),
    StaticShaderSpec(
        shader_id="Spatial3DMetalRenderers:PBR",
        rel_path="Views/Stages/Spatial3DMetalRenderers.swift",
        anchor="let kMetalPBRShaderSource",
        language_version="default",
        required_functions=(
            "pbr_vertex",
            "pbr_fragment",
        ),
    ),
    StaticShaderSpec(
        shader_id="Spatial3DMetalRenderers:HDRI360",
        rel_path="Views/Stages/Spatial3DMetalRenderers.swift",
        anchor="let kMetalHDRI360ShaderSource",
        language_version="default",
        required_functions=(
            "hdri_vertex",
            "hdri_fragment",
        ),
    ),
    StaticShaderSpec(
        shader_id="Spatial3DMetalRenderers:Splat",
        rel_path="Views/Stages/Spatial3DMetalRenderers.swift",
        anchor="let kMetalGaussianSplatShaderSource",
        language_version="default",
        required_functions=(
            "splat_vertex",
            "splat_fragment",
        ),
    ),
    StaticShaderSpec(
        shader_id="CompareModalityStagesView",
        rel_path="Views/Stages/CompareModalityStagesView.swift",
        anchor="static let mslSource",
        language_version="default",
        required_functions=(
            "trove_stage_quad_vs",
            "dual_lut_fs",
        ),
    ),
    StaticShaderSpec(
        shader_id="LUTGradeStageView",
        rel_path="Views/Stages/LUTGradeStageView.swift",
        anchor="static let mslSource",
        language_version="default",
        required_functions=(
            "trove_stage_quad_vs",
            "lut_fs",
        ),
    ),
    StaticShaderSpec(
        shader_id="SyncedVideoCompareController",
        rel_path="Views/SyncedVideoCompareController.swift",
        anchor="static let shaderSource",
        language_version="default",
        required_functions=(
            "trove_stage_quad_vs",
            "dual_vid_fs",
        ),
    ),
)

# All Swift files that legitimately call `makeLibrary(source:)`.
# Keeping this set checked ensures any newly added inline MSL site is registered here.
KNOWN_MAKE_LIBRARY_SOURCE_FILES = frozenset(
    {
        "Render/MetalWallRenderer.swift",
        "Render/MetalStageCaches.swift",
        "Render/LutWallRenderer.swift",
        "Render/MetalScopeEngine.swift",
        "Render/MetalAtlasHostView.swift",
        "Views/Stages/MotionVideoStageView.swift",
        "Views/Stages/Spatial3DMetalRenderers.swift",
        "Views/Stages/CompareModalityStagesView.swift",
        "Views/Stages/LUTGradeStageView.swift",
        "Views/SyncedVideoCompareController.swift",
        "Views/Stages/MetalShaderSandboxView.swift",
    }
)


def extract_multiline_literal(
    file_path: pathlib.Path,
    rel_path: str,
    anchor: str,
    start_after_line: int = 1,
) -> Tuple[int, List[MappedLine]]:
    """Extracts a Swift `\"\"\" ... \"\"\"` multiline string literal following `anchor`.

    Follows Swift's exact multiline string indentation stripping rules and preserves
    exact 1-based Swift source line numbers for every emitted line.
    """
    raw_lines = file_path.read_text(encoding="utf-8").splitlines()
    open_idx: Optional[int] = None
    for idx in range(start_after_line - 1, len(raw_lines)):
        line = raw_lines[idx]
        if anchor in line and not line.lstrip().startswith("//"):
            # Opening """ may be on the anchor line or the very next non-comment line.
            if '"""' in line:
                open_idx = idx
                break
            for lookahead in range(idx + 1, min(idx + 4, len(raw_lines))):
                if '"""' in raw_lines[lookahead] and not raw_lines[lookahead].lstrip().startswith("//"):
                    open_idx = lookahead
                    break
            if open_idx is not None:
                break

    if open_idx is None:
        raise RuntimeError(f"Could not locate multiline literal for anchor {anchor!r} in {rel_path}")

    close_idx: Optional[int] = None
    for idx in range(open_idx + 1, len(raw_lines)):
        if raw_lines[idx].lstrip().startswith('"""'):
            close_idx = idx
            break

    if close_idx is None:
        raise RuntimeError(f"Unterminated multiline literal starting at {rel_path}:{open_idx + 1}")

    closing_line = raw_lines[close_idx]
    closing_indent = closing_line[: len(closing_line) - len(closing_line.lstrip(" \t"))]

    mapped: List[MappedLine] = []
    for idx in range(open_idx + 1, close_idx):
        line = raw_lines[idx]
        if closing_indent and line.startswith(closing_indent):
            stripped = line[len(closing_indent) :]
        elif not line.strip():
            stripped = ""
        else:
            stripped = line
        mapped.append((stripped, rel_path, idx + 1))

    return (open_idx + 2, mapped)


def resolve_interpolations(
    lines: List[MappedLine],
    fragments: Dict[str, List[MappedLine]],
    shader_id: str,
) -> List[MappedLine]:
    out: List[MappedLine] = []
    for text, rel_path, line_no in lines:
        m = INTERP_LINE_RE.match(text)
        if m:
            indent, expr = m.group(1), m.group(2).strip()
            if expr not in fragments:
                raise RuntimeError(
                    f"Unresolved MSL interpolation '\\({expr})' in {shader_id} ({rel_path}:{line_no})"
                )
            for frag_text, frag_rel, frag_line in fragments[expr]:
                out.append((f"{indent}{frag_text}" if frag_text else "", frag_rel, frag_line))
        else:
            # Guard against unexpected inline interpolation not on its own line.
            if "\\(" in text:
                exprs = re.findall(r"\\\(([^)]+)\)", text)
                expanded = text
                for expr in exprs:
                    expr_clean = expr.strip()
                    if expr_clean not in fragments:
                        raise RuntimeError(
                            f"Unresolved inline MSL interpolation '\\({expr_clean})' in {shader_id} ({rel_path}:{line_no})"
                        )
                    replacement = "\n".join(ft for ft, _, _ in fragments[expr_clean])
                    expanded = expanded.replace(f"\\({expr})", replacement)
                for sub in expanded.splitlines():
                    out.append((sub, rel_path, line_no))
            else:
                out.append((text, rel_path, line_no))
    return out


def compute_variant_sha256(language_version: str, required_functions: Tuple[str, ...], source: str) -> str:
    h = hashlib.sha256()
    h.update(language_version.encode("utf-8"))
    h.update(b"\0")
    h.update(",".join(required_functions).encode("utf-8"))
    h.update(b"\0")
    h.update(source.encode("utf-8"))
    return h.hexdigest()


def build_sandbox_canaries(source_root: pathlib.Path) -> List[ResolvedShader]:
    rel_path = "Views/Stages/MetalShaderSandboxView.swift"
    sandbox_file = source_root / rel_path
    preamble_start, preamble_lines = extract_multiline_literal(sandbox_file, rel_path, "let preamble =")

    # Locate `definesMainImage` and final inline `else` branches inside `wrapIntoSandboxMSL`.
    raw_lines = sandbox_file.read_text(encoding="utf-8").splitlines()
    inline_else_line = None
    main_image_if_line = None
    for idx, line in enumerate(raw_lines, 1):
        if idx < preamble_start:
            continue
        stripped = line.strip()
        if stripped.startswith("} else if definesMainImage {"):
            main_image_if_line = idx
        elif stripped.startswith("} else {") and main_image_if_line is not None and inline_else_line is None:
            inline_else_line = idx
            break

    if main_image_if_line is None or inline_else_line is None:
        raise RuntimeError(f"Could not locate wrapIntoSandboxMSL branches in {rel_path}")

    inline_start, inline_lines = extract_multiline_literal(
        sandbox_file, rel_path, 'return """', start_after_line=inline_else_line
    )
    main_img_start, main_img_lines = extract_multiline_literal(
        sandbox_file, rel_path, 'return """', start_after_line=main_image_if_line
    )

    canaries: List[ResolvedShader] = []
    canary_specs = [
        (
            "MetalShaderSandboxView:inline",
            inline_start,
            inline_lines,
            [("return float4(uv, 0.5, 1.0);", rel_path, inline_start)],
        ),
        (
            "MetalShaderSandboxView:mainImage",
            main_img_start,
            main_img_lines,
            [
                (
                    "float4 mainImage(float2 uv, float u_time, float2 u_resolution, float2 u_mouse, texture2d<float> u_tex0, sampler u_samp) {",
                    rel_path,
                    main_img_start,
                ),
                (
                    "    (void)u_time; (void)u_resolution; (void)u_mouse; (void)u_tex0; (void)u_samp;",
                    rel_path,
                    main_img_start,
                ),
                ("    return float4(uv, 0.5, 1.0);", rel_path, main_img_start),
                ("}", rel_path, main_img_start),
            ],
        ),
    ]

    for cid, start_line, tpl_lines, body_lines in canary_specs:
        local_frags = {
            "preamble": preamble_lines,
            "guardedBody": body_lines,
        }
        resolved = resolve_interpolations(tpl_lines, local_frags, cid)
        source = "\n".join(t for t, _, _ in resolved) + "\n"
        line_map = tuple((r, ln) for _, r, ln in resolved)
        req = ("trove_sandbox_vs", "trove_sandbox_fs")
        canaries.append(
            ResolvedShader(
                shader_id=cid,
                rel_path=rel_path,
                start_line=start_line,
                language_version="default",
                required_functions=req,
                source=source,
                line_map=line_map,
                sha256=compute_variant_sha256("default", req, source),
            )
        )
    return canaries


def extract_all_shaders(source_root: pathlib.Path, filter_substr: Optional[str] = None) -> List[ResolvedShader]:
    fragments: Dict[str, List[MappedLine]] = {}
    for spec in SHARED_FRAGMENTS:
        _, lines = extract_multiline_literal(source_root / spec.rel_path, spec.rel_path, spec.anchor)
        for key in spec.keys:
            fragments[key] = lines

    resolved_list: List[ResolvedShader] = []
    for spec in STATIC_SHADERS:
        if filter_substr and filter_substr.lower() not in spec.shader_id.lower():
            continue
        start_line, raw_lines = extract_multiline_literal(source_root / spec.rel_path, spec.rel_path, spec.anchor)
        resolved = resolve_interpolations(raw_lines, fragments, spec.shader_id)
        source = "\n".join(t for t, _, _ in resolved) + "\n"
        line_map = tuple((r, ln) for _, r, ln in resolved)
        resolved_list.append(
            ResolvedShader(
                shader_id=spec.shader_id,
                rel_path=spec.rel_path,
                start_line=start_line,
                language_version=spec.language_version,
                required_functions=spec.required_functions,
                source=source,
                line_map=line_map,
                sha256=compute_variant_sha256(spec.language_version, spec.required_functions, source),
            )
        )

    for canary in build_sandbox_canaries(source_root):
        if filter_substr and filter_substr.lower() not in canary.shader_id.lower():
            continue
        resolved_list.append(canary)

    return resolved_list


def check_unregistered_make_library_sites(source_root: pathlib.Path) -> List[str]:
    unregistered: List[str] = []
    for swift_file in sorted(source_root.rglob("*.swift")):
        rel = swift_file.relative_to(source_root).as_posix()
        text = swift_file.read_text(encoding="utf-8", errors="replace")
        if "makeLibrary(source:" in text and rel not in KNOWN_MAKE_LIBRARY_SOURCE_FILES:
            unregistered.append(rel)
    return unregistered


def ensure_checker_binary(verbose: bool = False) -> pathlib.Path:
    BUILD_TOOLS_DIR.mkdir(parents=True, exist_ok=True)
    need_build = True
    if CHECKER_BIN.exists() and os.access(CHECKER_BIN, os.X_OK):
        if CHECKER_BIN.stat().st_mtime >= TOOL_SWIFT.stat().st_mtime:
            need_build = False

    if not need_build:
        return CHECKER_BIN

    t0 = time.perf_counter()
    sdk_proc = subprocess.run(
        ["xcrun", "--show-sdk-path"],
        capture_output=True,
        text=True,
        check=False,
    )
    cmd = ["swiftc", "-O"]
    if sdk_proc.returncode == 0 and sdk_proc.stdout.strip():
        cmd += ["-sdk", sdk_proc.stdout.strip()]
    tmp_bin = CHECKER_BIN.with_name(f"{CHECKER_BIN.name}.tmp.{os.getpid()}")
    cmd += [
        "-framework",
        "Metal",
        "-framework",
        "Foundation",
        str(TOOL_SWIFT),
        "-o",
        str(tmp_bin),
    ]
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        if tmp_bin.exists():
            tmp_bin.unlink(missing_ok=True)
        raise RuntimeError(f"Failed to compile {TOOL_SWIFT.name}:\n{res.stderr}\n{res.stdout}")
    os.replace(tmp_bin, CHECKER_BIN)
    if verbose:
        dt_ms = (time.perf_counter() - t0) * 1000.0
        print(f"[Metal] Compiled {CHECKER_BIN.relative_to(REPO_ROOT)} in {dt_ms:.1f} ms")
    return CHECKER_BIN


def compute_tool_hash() -> str:
    h = hashlib.sha256()
    for p in (TOOL_SWIFT, pathlib.Path(__file__).resolve()):
        h.update(p.read_bytes())
        h.update(b"\0")
    return h.hexdigest()


def load_cache(cache_path: pathlib.Path, tool_hash: str) -> Dict[str, object]:
    if not cache_path.exists():
        return {}
    try:
        data = json.loads(cache_path.read_text(encoding="utf-8"))
        if data.get("schema") != CACHE_SCHEMA_VERSION or data.get("tool_hash") != tool_hash:
            return {}
        return data
    except Exception:
        return {}


def save_cache(cache_path: pathlib.Path, data: Dict[str, object]) -> None:
    cache_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = cache_path.with_name(f"{cache_path.name}.tmp.{os.getpid()}")
    tmp.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(tmp, cache_path)


def format_mapped_diagnostics(
    shader: ResolvedShader,
    raw_diag: str,
    source_root: pathlib.Path,
) -> str:
    """Maps every `program_source:L:C:` line back to exact `<swift_file>:<swift_line>:<col>`."""
    try:
        prefix = source_root.relative_to(REPO_ROOT).as_posix()
    except ValueError:
        prefix = str(source_root)

    out_lines: List[str] = []
    for line in raw_diag.splitlines():
        def _repl(match: re.Match[str]) -> str:
            msl_line = int(match.group(1))
            col = match.group(2)
            idx = msl_line - 1
            if 0 <= idx < len(shader.line_map):
                rel_swift, swift_line = shader.line_map[idx]
                loc = f"{prefix}/{rel_swift}:{swift_line}"
                if col:
                    loc += f":{col}"
                return f"{loc} [MSL:{msl_line}]:"
            return match.group(0)

        out_lines.append(MSL_DIAG_RE.sub(_repl, line))
    return "\n".join(out_lines)


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Static Metal Shader (MSL) pre-flight validator")
    parser.add_argument("--no-cache", action="store_true", help="Ignore SHA-256 cache and run full GPU compilation")
    parser.add_argument("--filter", type=str, default=None, help="Only validate shaders whose ID contains this substring")
    parser.add_argument("--source-root", type=str, default=None, help="Override Sources/TroveNative root (for testing)")
    parser.add_argument("--cache-file", type=str, default=None, help="Override cache file path")
    parser.add_argument("--json", action="store_true", help="Output JSON summary")
    parser.add_argument("-v", "--verbose", action="store_true", help="Verbose per-shader output")
    args = parser.parse_args(argv)

    t_total_start = time.perf_counter()

    # 1. Linux & toolchain safety gate
    if sys.platform != "darwin":
        msg = f"[Metal][SKIP] non-Darwin platform ({sys.platform}); skipping Metal GPU shader pre-flight"
        if args.json:
            print(json.dumps({"ok": True, "skipped": True, "reason": msg}))
        else:
            print(msg)
        return 0

    if shutil.which("swiftc") is None:
        msg = "[Metal][SKIP] swiftc not found on PATH; skipping Metal GPU shader pre-flight"
        if args.json:
            print(json.dumps({"ok": True, "skipped": True, "reason": msg}))
        else:
            print(msg)
        return 0

    source_root = pathlib.Path(args.source_root).resolve() if args.source_root else DEFAULT_SOURCE_ROOT
    cache_path = pathlib.Path(args.cache_file).resolve() if args.cache_file else CACHE_FILE
    use_cache = (not args.no_cache) and (args.source_root is None or args.cache_file is not None)

    # 2. Completeness check: make sure no unregistered file added `makeLibrary(source:)`
    unregistered = check_unregistered_make_library_sites(source_root)
    if unregistered:
        print(
            "[Metal][FAIL] Found unregistered `makeLibrary(source:)` file(s) not covered by check_metal_shaders.py:",
            file=sys.stderr,
        )
        for rel in unregistered:
            print(f"  - {rel}", file=sys.stderr)
        return 1

    # 3. Extract all shaders + resolve interpolations + build exact Swift line maps
    try:
        shaders = extract_all_shaders(source_root, filter_substr=args.filter)
    except Exception as exc:
        print(f"[Metal][FAIL] Shader extraction error: {exc}", file=sys.stderr)
        return 1

    if not shaders:
        print(f"[Metal][FAIL] No shaders matched filter {args.filter!r}", file=sys.stderr)
        return 1

    total_fns = sum(len(s.required_functions) for s in shaders)
    tool_hash = compute_tool_hash()
    cache = load_cache(cache_path, tool_hash) if use_cache else {}
    cached_variants: Dict[str, Dict[str, object]] = cache.get("variants", {}) if isinstance(cache.get("variants"), dict) else {}

    # Check if checker binary is already compiled; if cache covers all shaders AND binary exists -> fast ~25 ms skip
    bin_ready = CHECKER_BIN.exists() and os.access(CHECKER_BIN, os.X_OK) and (
        CHECKER_BIN.stat().st_mtime >= TOOL_SWIFT.stat().st_mtime
    )
    dirty_shaders: List[ResolvedShader] = []
    if use_cache and bin_ready:
        for s in shaders:
            entry = cached_variants.get(s.shader_id)
            if not (
                isinstance(entry, dict)
                and entry.get("sha256") == s.sha256
                and entry.get("status") == "ok"
            ):
                dirty_shaders.append(s)
    else:
        dirty_shaders = list(shaders)

    if not dirty_shaders:
        elapsed_ms = (time.perf_counter() - t_total_start) * 1000.0
        device_name = cache.get("device_name", "cached")
        if args.json:
            print(
                json.dumps(
                    {
                        "ok": True,
                        "skipped": False,
                        "cached": True,
                        "deviceName": device_name,
                        "variants": len(shaders),
                        "entrypoints": total_fns,
                        "elapsedMs": round(elapsed_ms, 2),
                    }
                )
            )
        else:
            print(
                f"[Metal][OK] {len(shaders)} shader variants ({total_fns} entrypoints) cached clean in {elapsed_ms:.1f} ms (device: {device_name})"
            )
        return 0

    # 4. Ensure native Swift/Metal validator binary is built
    try:
        checker_bin = ensure_checker_binary(verbose=args.verbose)
    except Exception as exc:
        print(f"[Metal][FAIL] {exc}", file=sys.stderr)
        return 1

    # 5. Run GPU validation on dirty shaders
    req_payload = {
        "shaders": [
            {
                "id": s.shader_id,
                "languageVersion": s.language_version,
                "source": s.source,
                "requiredFunctions": list(s.required_functions),
            }
            for s in dirty_shaders
        ]
    }
    proc = subprocess.run(
        [str(checker_bin)],
        input=json.dumps(req_payload).encode("utf-8"),
        capture_output=True,
        check=False,
    )
    if proc.returncode not in (0, 1):
        print(f"[Metal][FAIL] trove-msl-check exited with code {proc.returncode}:", file=sys.stderr)
        if proc.stderr:
            print(proc.stderr.decode("utf-8", errors="replace"), file=sys.stderr)
        return 1

    try:
        resp = json.loads(proc.stdout.decode("utf-8"))
    except Exception as exc:
        print(f"[Metal][FAIL] Invalid JSON from trove-msl-check: {exc}", file=sys.stderr)
        print(proc.stdout.decode("utf-8", errors="replace"), file=sys.stderr)
        return 1

    if resp.get("skipped"):
        reason = resp.get("skipReason", "no Metal GPU available")
        msg = f"[Metal][SKIP] {reason}"
        if args.json:
            print(json.dumps({"ok": True, "skipped": True, "reason": reason}))
        else:
            print(msg)
        return 0

    shader_by_id = {s.shader_id: s for s in dirty_shaders}
    failures = 0
    skipped_variants = 0
    results = resp.get("results", [])

    # Update cache map cleanly
    new_variants_cache: Dict[str, Dict[str, object]] = dict(cached_variants)

    for r in results:
        sid = r["id"]
        s = shader_by_id[sid]
        if r.get("skipped"):
            skipped_variants += 1
            if args.verbose:
                print(f"  [SKIP] {sid} ({r.get('languageVersion')}): {r.get('skipReason')}")
            continue
        if r.get("ok"):
            new_variants_cache[sid] = {
                "sha256": s.sha256,
                "status": "ok",
                "functions": r.get("checkedFunctions", len(s.required_functions)),
            }
            if args.verbose:
                print(
                    f"  [OK]   {sid:34s} lang={s.language_version:7s} fns={r.get('checkedFunctions', 0):2d} ({r.get('compileMs', 0.0):.1f} ms)"
                )
        else:
            failures += 1
            new_variants_cache.pop(sid, None)
            print(
                f"[Metal][FAIL] {sid} (lang={s.language_version}, source={s.rel_path}:{s.start_line}):",
                file=sys.stderr,
            )
            missing = r.get("missingFunctions") or []
            if missing:
                print(f"  Missing required Metal function(s): {', '.join(missing)}", file=sys.stderr)
            diag = r.get("diagnostics")
            if diag:
                mapped = format_mapped_diagnostics(s, diag, source_root)
                for dline in mapped.splitlines():
                    print(f"  {dline}", file=sys.stderr)

    if use_cache:
        save_cache(
            cache_path,
            {
                "schema": CACHE_SCHEMA_VERSION,
                "tool_hash": tool_hash,
                "device_name": resp.get("deviceName"),
                "supports_metal3": resp.get("supportsMetal3", False),
                "variants": new_variants_cache,
            },
        )

    elapsed_ms = (time.perf_counter() - t_total_start) * 1000.0
    gpu_ms = float(resp.get("totalGpuMs", 0.0))
    device_name = resp.get("deviceName", "unknown")

    if args.json:
        print(
            json.dumps(
                {
                    "ok": failures == 0,
                    "skipped": False,
                    "cached": False,
                    "deviceName": device_name,
                    "supportsMetal3": resp.get("supportsMetal3", False),
                    "variantsTotal": len(shaders),
                    "variantsCompiled": len(dirty_shaders),
                    "variantsSkipped": skipped_variants,
                    "entrypoints": total_fns,
                    "failures": failures,
                    "gpuMs": round(gpu_ms, 2),
                    "elapsedMs": round(elapsed_ms, 2),
                }
            )
        )
    elif failures == 0:
        skip_note = f", {skipped_variants} skipped (no Metal3)" if skipped_variants else ""
        print(
            f"[Metal][OK] {len(shaders)} shader variants ({total_fns} entrypoints, {len(dirty_shaders)} compiled{skip_note}) "
            f"passed on {device_name} in {elapsed_ms:.1f} ms (GPU: {gpu_ms:.1f} ms)"
        )
    else:
        print(
            f"[Metal][FAIL] {failures}/{len(dirty_shaders)} shader variant(s) failed on {device_name} ({elapsed_ms:.1f} ms)",
            file=sys.stderr,
        )

    return 0 if failures == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
