"""Summarize a generated TroveVerify run without copying library data or test paths."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
from statistics import median


def load(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def window_report(path: Path) -> dict:
    # The window probes write one compact JSON object after diagnostic lines.
    for line in reversed(path.read_text(encoding="utf-8").splitlines()):
        if line.startswith("{"):
            return json.loads(line)
    raise ValueError(f"No window result in {path.name}")


def summarize(root: Path, *, windows: bool, profile: bool) -> dict:
    flows = load(root / "flows.json")
    result = {
        "passed": flows["passed"],
        "e2e": {key: flows[key] for key in ("total", "passed_count", "failed_count")},
        "workspaces": {},
    }
    workspace_outputs = []
    for language in ("zh-Hans", "en"):
        lines = (root / f"workspace-{language}.log").read_text(encoding="utf-8").splitlines()
        groups = [s.removeprefix("[workspace] ").removesuffix(" PASS")
                  for s in lines if s.startswith("[workspace] ") and s.endswith(" PASS")]
        images = sorted((root / f"controls-{language}").glob("*.png"))
        screenshots = [path.name for path in images if path.stat().st_size > 0]
        workspace_outputs.append((groups, screenshots))
        failed = any(s.startswith("[workspace] ") and " FAILED" in s for s in lines)
        passed = bool(groups and screenshots and len(screenshots) == len(images) and not failed)
        result["passed"] &= passed
        result["workspaces"][language] = {
            "passed": passed,
            "groups_passed": groups,
            "screenshots": len(screenshots),
        }
    result["workspace_outputs_match"] = workspace_outputs[0] == workspace_outputs[1]
    result["passed"] &= result["workspace_outputs_match"]
    if windows:
        day = window_report(root / "day0.log")
        live = window_report(root / "live.log")
        rows = live["workspace_changes"]
        checks = dict(live["checks"])
        checks["visual_samples"] = live["live_scroll_blank_samples"] > 0 and live["live_scroll_settled_cards"] > 0
        checks["stable_switches"] = bool(rows) and all(row["stable"] for row in rows)
        live_passed = live["passed"] and all(checks.values())
        result["passed"] &= day["passed"] and live_passed
        result["windows"] = {
            "day0_passed": day["passed"],
            "live_passed": live_passed,
            "failed_checks": [key for key, ok in checks.items() if not ok],
            "items": load(root / "import.json")["imported"],
            "display_hz": live["display_max_fps"],
            "scroll_p99_ms": live["live_scroll_dt_p99_ms"],
            "resize_p99_ms": live["live_resize_dt_p99_ms"],
            "blank_samples": live["live_scroll_blank_samples"],
            "max_blank_ratio": live["live_scroll_blank_ratio_max"] if live["live_scroll_blank_samples"] else None,
            "settled_blank_ratio": live["live_scroll_settled_blank_ratio"] if live["live_scroll_settled_cards"] else None,
            "workspace_elapsed_seconds": round(live["workspace_elapsed_seconds"], 2),
            "switches": len(rows),
            "stable": sum(row["stable"] for row in rows),
            "max_top_delta_pt": max((row["top_delta_pt"] for row in rows if row["cycle"] == 1), default=None),
            "max_anchor_drift_pt": max((row["anchor_drift_pt"] for row in rows if row["cycle"] > 1), default=None),
        }
        if rows:
            # Use the same workspace for memory comparisons. Different widths and
            # inspector contents can have different steady-state backing stores.
            samples = [row["footprint_mib"] for row in rows if row["target"] == rows[-1]["target"]]
            result["windows"]["footprint_mib"] = {
                "workspace": rows[-1]["target"],
                "samples": len(samples),
                "first": round(samples[0], 2),
                "median": round(median(samples), 2),
                "last": round(samples[-1], 2),
                "peak": round(max(samples), 2),
            }
    if profile:
        records = [load(root / f"records-{n}.json") for n in range(1, 4)]
        result["passed"] &= all(run["passed"] for run in records)
        result["records"] = {
            "receipts": [run["receipts"] for run in records],
            "entries": [run["entries"] for run in records],
            "passed": [run["passed"] for run in records],
            "median_empty_ms": median(run["empty_ms"] for run in records),
            "median_load_ms": median(run["load_ms"] for run in records),
            "median_detail_page_ms": median(run["detail_page_ms"] for run in records),
        }
        runs = [load(root / f"wall-{n}.json") for n in range(1, 4)]
        result["passed"] &= all(run["passed"] for run in runs)
        result["scale"] = {
            "items": [run["item_count"] for run in runs],
            "passed": [run["passed"] for run in runs],
            "median_open_ms": median(run["open_500k_ms"] for run in runs),
            "median_query_ms": median(run["query_all_500k_ms"] for run in runs),
            "median_rebind_p95_ms": median(run["rebind_delta"]["p95_ms"] for run in runs),
        }
    return result


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", type=Path)
    parser.add_argument("--windows", action="store_true")
    parser.add_argument("--profile", action="store_true")
    args = parser.parse_args()
    try:
        result = summarize(args.report, windows=args.windows, profile=args.profile)
    except (OSError, ValueError, KeyError) as error:
        parser.error(f"Incomplete workflow reports ({error})")
    print(json.dumps(result, indent=2, ensure_ascii=False))
    if not result["passed"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
