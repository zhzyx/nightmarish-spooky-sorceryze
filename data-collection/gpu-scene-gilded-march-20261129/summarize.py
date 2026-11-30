"""Verify the balanced timing matrix and summarize the five Gilded March camera segments."""

import argparse
import csv
import itertools
import json
import math
from pathlib import Path
from statistics import median

VIEWS = ("south", "overview", "crossing", "keep", "walk")
METRICS = ("frame", "cpu", "gpu")


def quantile(values, q):
    ordered = sorted(values)
    return ordered[math.ceil(len(ordered) * q) - 1]


def statistics(rows):
    result = {"n_frames": len(rows)}
    for index, metric in enumerate(METRICS):
        vals = [r[index] for r in rows]
        if any(not math.isfinite(v) or v <= 0 for v in vals):
            raise ValueError("Invalid frame timing")
        for percentile in (50, 95, 99):
            result[f"{metric}_p{percentile}_ms"] = round(quantile(vals, percentile / 100), 4)
    for index, name in enumerate(("visible_draws", "shadow_draws", "estimated_visible_primitives"), 3):
        result[f"{name}_median"] = median(r[index] for r in rows)
    return result


def write_table(path, records):
    with path.open("w", newline="", encoding="utf-8-sig") as f:
        writer = csv.DictWriter(f, fieldnames=records[0].keys())
        writer.writeheader()
        writer.writerows(records)


def summarize(raw, destination):
    summary, paired, per_run, routes = [], [], [], []
    for driver in ("d3d12", "vulkan"):
        for profile, modes in (("default", ("off", "both")), ("spatial", ("off", "batch", "cull", "both"))):
            baseline = {}
            for mode in modes:
                prefix = f"{driver}-{profile}-{mode}"
                audit = json.loads((raw / f"{prefix}-audit.json").read_bytes())
                timing = [json.loads((raw / f"{prefix}-r{i}.json").read_bytes()) for i in range(1, 5)]
                for run in [audit, *timing]:
                    if (run["driver"], run["profile"], run["mode"]) != (driver, profile, mode):
                        raise ValueError(f"Run metadata mismatch: {prefix}")
                if (
                    not audit["audit"]
                    or any(r["audit"] for r in timing)
                    or [r["repeat"] for r in timing] != [1, 2, 3, 4]
                ):
                    raise ValueError(f"Incomplete timing/audit matrix: {prefix}")
                for view in VIEWS:
                    observations = audit["route"][view]
                    if (profile == "default" or mode == "off") and observations:
                        raise ValueError(f"Unexpected active route: {prefix}/{view}")
                    route = {
                        "driver": driver,
                        "profile": profile,
                        "mode": mode,
                        "view": view,
                        "callback_count": sum(d["frames"] for d in observations),
                    }
                    for key in ("runs", "batches", "candidates", "visible", "draws"):
                        counts = [d[key] for d in observations]
                        route[key + "_min"] = min(counts, default=None)
                        route[key + "_max"] = max(counts, default=None)
                    for field, left, right in (("rejected", "candidates", "visible"), ("draws_saved", "runs", "draws")):
                        deltas = [d[left] - d[right] for d in observations]
                        route[field + "_min"] = min(deltas, default=None)
                        route[field + "_max"] = max(deltas, default=None)
                    routes.append(route)
                for view in (*VIEWS, "all"):
                    individual = []
                    pooled = []
                    key = {"driver": driver, "profile": profile, "mode": mode, "view": view}
                    for repeat, r in enumerate(timing, 1):
                        rows = (
                            r["views"][view]
                            if view != "all"
                            else list(itertools.chain.from_iterable(r["views"][v] for v in VIEWS))
                        )
                        if len(rows) != 120 * (len(VIEWS) if view == "all" else 1):
                            raise ValueError(f"Incomplete frame sequence: {prefix}/{view}/{repeat}")
                        pooled.extend(rows)
                        result = statistics(rows)
                        individual.append(result)
                        per_run.append({**key, "repeat": repeat, **result})
                    pooled_stats = statistics(pooled)
                    summary.append({**key, "rounds": len(individual), **pooled_stats})
                    if mode == "off":
                        baseline[view] = (pooled_stats, individual)
                    else:
                        before, repeats = baseline[view]
                        item = dict(key)
                        for metric in METRICS:
                            field = metric + "_p95_ms"
                            differences = [
                                round(after[field] - start[field], 4) for after, start in zip(individual, repeats)
                            ]
                            item[metric + "_pooled_p95_delta_ms"] = round(pooled_stats[field] - before[field], 4)
                            item[metric + "_paired_p95_min_ms"] = min(differences)
                            item[metric + "_paired_p95_max_ms"] = max(differences)
                            item[metric + "_paired_p95_median_ms"] = round(median(differences), 4)
                        paired.append(item)
    destination.mkdir(parents=True, exist_ok=True)
    for name, records in (("summary", summary), ("paired", paired), ("per-run", per_run), ("routes", routes)):
        write_table(destination / f"{name}.csv", records)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("raw", type=Path)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    summarize(args.raw, args.destination)
