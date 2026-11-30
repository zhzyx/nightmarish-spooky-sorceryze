"""Rebuild paired reflection timings from timing.json and raw process manifests."""

import argparse
import json
import math
import statistics
import zipfile
from pathlib import Path

from summarize_ssao_march import compare


def percentile(values, fraction):
    return sorted(values)[math.ceil(len(values) * fraction) - 1] if values else None


def summarize(folder, report, archive):
    runs = report["runs"]
    cells = sorted({r["cell"] for r in runs})
    index = {(r["cell"], r["round"]): r for r in runs}
    if len(index) != 4 * len(cells) or len(index) != len(runs):
        raise ValueError(f"Incomplete or duplicate rounds in {folder}")
    capture = {}
    for r in runs:
        name = f"{r['driver']}-{r['resolution']}-{r['lights']}-r{r['round']}-{r['cell']}"
        for filename in ("manifest.json", "invocation.json"):
            path = folder / name / filename
            archive.write(path, f"{folder.name}/{name}/{filename}")
        rows = json.loads((folder / name / "manifest.json").read_text(encoding="utf8"))["timing"]
        if len(rows) != 90:
            raise ValueError(f"Expected 90 frames in {name}")
        # Combine GPU intervals per frame before taking their quantiles.
        owned_stage = [
            row["gbuffer_gpu_ms"] + row["deferred_light_gpu_ms"]
            for row in rows
            if r["cell"].startswith("D-") and "gbuffer_gpu_ms" in row and "deferred_light_gpu_ms" in row
        ]
        if r["cell"].startswith("F-"):
            owned_stage = [row["forward_opaque_gpu_ms"] for row in rows if "forward_opaque_gpu_ms" in row]
        r["stats"]["opaque_stages_gpu_ms"] = {
            "n": len(owned_stage),
            "p50": percentile(owned_stage, 0.5),
            "p95": percentile(owned_stage, 0.95),
        }
        capture[name] = {
            k: r[k] for k in ("routes", "ssr_frames", "probe_faces", "probe_filters", "frames_with_probe_capture")
        }
        for label, with_work in (("capture_or_filter", True), ("without_capture_and_filter", False)):
            subset = [
                row for row in rows if bool(row.get("reflection_faces") or row.get("reflection_filters")) == with_work
            ]
            if subset:
                capture[name][label] = {"frames": len(subset)}
                for metric in ("frame_gpu_ms", "viewport_gpu_ms", "wall_ms", "draw_submit_ms"):
                    values = [row[metric] for row in subset if metric in row]
                    if values:
                        capture[name][label][metric] = {"p95": percentile(values, 0.95), "max": max(values)}
    group = next(iter(report["groups"].values()))
    for cell in cells:
        group[cell]["opaque_stages_gpu_ms"] = {}
        for q in ("p50", "p95"):
            values = [index[cell, i]["stats"]["opaque_stages_gpu_ms"][q] for i in range(1, 5)]
            group[cell]["opaque_stages_gpu_ms"][q] = (
                None
                if None in values
                else {"median": statistics.median(values), "same_path_span": max(values) - min(values)}
            )
    configs = sorted({cell[2:] for cell in cells})
    pairs = [(f"D-{c}", f"F-{c}") for c in configs]
    pairs += [(f"{m}-{c}", f"{m}-off") for m in "FD" for c in configs if c != "off"]
    comparisons = {}
    for a, b in pairs:
        comparison = comparisons[f"{a} minus {b}"] = {}
        for metric in runs[0]["stats"]:
            for q in ("p50", "p95"):
                values = [[index[cell, i]["stats"][metric][q] for i in range(1, 5)] for cell in (a, b)]
                if any(v is None for row in values for v in row):
                    continue
                comparison[f"{metric}_{q}"] = compare(*values)
    # Paired effect overhead on each route removes the D/F cost already present with the effect off.
    for config in configs:
        if config == "off":
            continue
        key = f"(D-{config} minus D-off) minus (F-{config} minus F-off)"
        comparison = comparisons[key] = {}
        for metric in runs[0]["stats"]:
            for q in ("p50", "p95"):
                costs = []
                for route in ("D", "F"):
                    active = [index[f"{route}-{config}", i]["stats"][metric][q] for i in range(1, 5)]
                    off = [index[f"{route}-off", i]["stats"][metric][q] for i in range(1, 5)]
                    if all(v is not None for v in active + off):
                        costs.append([a - b for a, b in zip(active, off)])
                if len(costs) == 2:
                    comparison[f"{metric}_{q}"] = compare(*costs)
    archive.write(folder / "timing.json", f"{folder.name}/timing.json")
    return {
        "binary_sha256": report["binary_sha256"],
        "adapter": runs[0]["adapter"],
        "groups": report["groups"],
        "failures": report["failures"],
        "observed_work": capture,
        "comparisons": comparisons,
        "ssr_static_probe": report.get("ssr_static_probe"),
    }


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("root", type=Path)
    p.add_argument("output", type=Path)
    args = p.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    names = [
        name
        for driver in ("d3d12", "vulkan")
        for name in (
            *(f"{prefix}probe-timing-{driver}-{n}" for prefix in ("", "optimized-") for n in (1, 64)),
            *(f"ssr-timing-{driver}-{n}-{res}" for n in (1, 64) for res in ("full", "half")),
            f"release-probe-timing-{driver}-64",
            f"ssr-combined-timing-{driver}",
        )
    ]
    groups = {}
    missing = []
    alerts = []
    zip_path = args.output / "performance-frames.zip"
    temp = zip_path.with_suffix(".tmp")
    with zipfile.ZipFile(temp, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
        for name in names:
            path = args.root / name / "timing.json"
            if not path.is_file():
                missing.append(name)
                continue
            try:
                report = json.loads(path.read_text(encoding="utf8"))
            except json.JSONDecodeError:
                missing.append(name)
                continue
            if not report["groups"]:
                missing.append(name)
                continue
            g = groups[name] = summarize(path.parent, report, archive)
            for pair, comparison in g["comparisons"].items():
                for metric, change in comparison.items():
                    if change["assessment"] == "slower_beyond_observed_range":
                        alerts.append([
                            name,
                            pair,
                            metric,
                            change["median_paired_delta_ms"],
                            change["max_same_path_span_ms"],
                        ])
    temp.replace(zip_path)
    builds = {}
    for name, new in groups.items():
        if not name.startswith("optimized-") or name.removeprefix("optimized-") not in groups:
            continue
        old = groups[name.removeprefix("optimized-")]
        changes = {}
        for pair, metrics in new["comparisons"].items():
            if not pair.startswith("("):
                continue
            changes[pair] = {
                m: {
                    "old_ms": old["comparisons"][pair][m]["median_paired_delta_ms"],
                    "new_ms": v["median_paired_delta_ms"],
                    "difference_ms": round(
                        v["median_paired_delta_ms"] - old["comparisons"][pair][m]["median_paired_delta_ms"], 6
                    ),
                }
                for m, v in metrics.items()
                if m in old["comparisons"][pair]
            }
        builds[name] = {
            "old_sha256": old["binary_sha256"],
            "new_sha256": new["binary_sha256"],
            "incremental_deferred_over_forward": changes,
        }
    dest = args.output / "performance.json"
    dest.with_suffix(".tmp").write_text(
        json.dumps(
            {
                "missing": missing,
                "groups": groups,
                "slower": alerts,
                "probe_builds_separate_batches": builds,
                "method": "Per process 90 measured frames after 80 warmup. Four rounds paired by round index. Positive delta means left slower. A change exceeds observed range only when all four differences have the same sign and their median exceeds the larger within-cell four-round range. On/off includes the cost of enabling the effect. GPU stage timestamps are not additive to CPU or wall time.",
            },
            indent=2,
        ),
        encoding="utf8",
    )
    dest.with_suffix(".tmp").replace(dest)
    print(f"{len(groups)}/{len(names)} groups; {len(alerts)} slower metrics")


if __name__ == "__main__":
    main()
