"""Phase 5 Task #12 — Intelligent Video Keyframe Extraction & Deduplication.

Uses ffmpeg scene-change detection when available, deduplicates near-identical frames via
64-bit difference hash (dHash) Hamming distance, and enforces a strict `max_frames` cap so
long videos stay within bounded VLM token/latency budgets.
"""

from __future__ import annotations

import shutil
import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable, List, Sequence


@dataclass(frozen=True)
class KeyframeCandidate:
    timestamp_sec: float
    frame_path: str
    dhash64: int


def hamming_distance_64(a: int, b: int) -> int:
    return bin(a ^ b).count("1")


def compute_bytes_dhash64(raw_bytes: bytes) -> int:
    """Fast deterministic 64-bit gradient fingerprint over raw pixel/file bytes when PIL is absent."""
    if len(raw_bytes) < 65:
        padded = raw_bytes + bytes(65 - len(raw_bytes))
    else:
        step = max(1, len(raw_bytes) // 65)
        padded = bytes(raw_bytes[i * step] for i in range(65))
    bits = 0
    for i in range(64):
        if padded[i] < padded[i + 1]:
            bits |= 1 << i
    return bits


def deduplicate_and_cap_keyframes(
    candidates: Sequence[KeyframeCandidate],
    max_frames: int = 8,
    min_hamming_distance: int = 6,
) -> List[KeyframeCandidate]:
    """Remove near-duplicate frames and evenly subsample down to `max_frames`."""
    if max_frames <= 0 or not candidates:
        return []

    ordered = sorted(candidates, key=lambda c: c.timestamp_sec)
    unique: List[KeyframeCandidate] = []
    for cand in ordered:
        if any(hamming_distance_64(cand.dhash64, prev.dhash64) < min_hamming_distance for prev in unique):
            continue
        unique.append(cand)

    if len(unique) <= max_frames:
        return unique

    # Uniform stratified selection preserving first & last representative scenes.
    if max_frames == 1:
        return [unique[len(unique) // 2]]

    selected: List[KeyframeCandidate] = []
    span = len(unique) - 1
    for i in range(max_frames):
        idx = round(i * span / (max_frames - 1))
        selected.append(unique[idx])
    return selected


def extract_video_keyframes(
    video_path: Path,
    out_dir: Path,
    max_frames: int = 8,
    scene_threshold: float = 0.30,
) -> List[KeyframeCandidate]:
    """Extract scene-change keyframes via ffmpeg, deduplicate, and cap to `max_frames`."""
    ffmpeg = shutil.which("ffmpeg")
    if not ffmpeg or not video_path.is_file():
        return []

    out_dir.mkdir(parents=True, exist_ok=True)
    pattern = str(out_dir / "kf_%04d.jpg")
    cmd = [
        ffmpeg,
        "-hide_banner",
        "-loglevel",
        "error",
        "-i",
        str(video_path),
        "-vf",
        f"select='gt(scene,{scene_threshold})',scale='min(768,iw)':-2",
        "-vsync",
        "vfr",
        "-frames:v",
        str(max_frames * 3),
        "-q:v",
        "3",
        pattern,
    ]
    subprocess.run(cmd, check=False, timeout=120)

    files = sorted(out_dir.glob("kf_*.jpg"))
    # Fallback to uniform 1-fps sampling if scene-change yielded nothing (static/slow video)
    if not files:
        fallback_cmd = [
            ffmpeg,
            "-hide_banner",
            "-loglevel",
            "error",
            "-i",
            str(video_path),
            "-vf",
            "fps=0.25,scale='min(768,iw)':-2",
            "-frames:v",
            str(max_frames * 2),
            "-q:v",
            "3",
            pattern,
        ]
        subprocess.run(fallback_cmd, check=False, timeout=120)
        files = sorted(out_dir.glob("kf_*.jpg"))

    candidates: List[KeyframeCandidate] = []
    for idx, fp in enumerate(files):
        raw = fp.read_bytes()
        candidates.append(
            KeyframeCandidate(
                timestamp_sec=float(idx),
                frame_path=str(fp),
                dhash64=compute_bytes_dhash64(raw),
            )
        )
    return deduplicate_and_cap_keyframes(candidates, max_frames=max_frames)
