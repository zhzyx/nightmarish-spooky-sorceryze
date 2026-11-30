"""Compare combined at 1080p with a static local probe and half-resolution SSR."""

import argparse
import statistics
from pathlib import Path

import run_benchmark as benchmark

ORDERS = ("F0 D0 D1 F1", "D0 F1 F0 D1", "F1 D1 D0 F0", "D1 F0 F1 D0")
CELLS = ("F0", "D0", "F1", "D1")
MODES = {"F": "forward", "D": "deferred"}
METRICS = ("gpu_ms", "cpu_ms", "cpu_in_batch_submit_gap_ms")


def grouped_timings(runs):
    result = {}
    for metric in METRICS:
        result[metric] = {}
        for percentile in ("p50", "p95"):
            values = {
                cell: [run["timing"][metric][percentile] for run in runs if run["cell"] == cell] for cell in CELLS
            }
            deltas = {
                name: [x - y for x, y in zip(values[left], values[right], strict=True)]
                for name, left, right in (
                    ("deferred_minus_forward_off", "D0", "F0"),
                    ("deferred_minus_forward_on", "D1", "F1"),
                    ("deferred_reflection_adder", "D1", "D0"),
                    ("forward_reflection_adder", "F1", "F0"),
                )
            }
            deltas["deferred_minus_forward_reflection_adder"] = [
                d - f
                for d, f in zip(deltas["deferred_reflection_adder"], deltas["forward_reflection_adder"], strict=True)
            ]
            result[metric][percentile] = {
                "cells": {
                    cell: {
                        "round_ms": samples,
                        "median_ms": statistics.median(samples),
                        "same_cell_span_ms": max(samples) - min(samples),
                    }
                    for cell, samples in values.items()
                },
                "paired_delta": {
                    name: {"round_ms": samples, "median_ms": statistics.median(samples)}
                    for name, samples in deltas.items()
                },
            }
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exe", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--drivers", nargs="+", choices=("vulkan", "d3d12"), default=["d3d12", "vulkan"])
    parser.add_argument("--phase", choices=("timing", "capture"), default="timing")
    parser.add_argument("--frames", type=int, default=120)
    parser.add_argument("--warmup", type=int, default=180)
    args = parser.parse_args()
    if args.frames < 2 or args.warmup < 60 or len(set(args.drivers)) != len(args.drivers):
        parser.error("use at least two samples, at least 60 warmup frames, and distinct backends")
    output = benchmark.output_dir(args.output)
    report = {
        "exe": str(args.exe.resolve()),
        "binary_sha256": benchmark.digest(args.exe),
        "scene": "combined",
        "phase": args.phase,
        "size": [1920, 1080],
        "lights": 64,
        "warmup": args.warmup,
        "cells": {"F0": "Forward+ off", "D0": "Deferred off", "F1": "Forward+ on", "D1": "Deferred on"},
        "feature_on": "static local reflection probe and half-resolution SSR",
        "runs": [],
        "groups": {},
    }
    projects = []
    try:
        orders = ORDERS if args.phase == "timing" else ("D1",)
        for index, order in enumerate(orders):
            drivers = args.drivers if index % 2 == 0 else args.drivers[::-1]
            for driver in drivers:
                for cell in order.split():
                    argv = [
                        "--exe",
                        str(args.exe),
                        "--scene",
                        "combined",
                        "--size",
                        "1920x1080",
                        "--lights",
                        "64",
                        "--driver",
                        driver,
                        "--phase",
                        args.phase,
                        "--frames",
                        str(args.frames),
                        "--warmup",
                        str(args.warmup),
                    ]
                    if cell[1] == "1":
                        argv.append("--combined-reflections")
                    settings = benchmark.get_args(argv)
                    name = f"{driver}-r{index + 1}-{cell}"
                    print(name, flush=True)
                    mode = MODES[cell[0]]
                    result = benchmark.run_engine(settings, output / name, mode, 64, args.phase, projects)
                    if result.get("failure"):
                        raise RuntimeError(f"{name}: {result['failure']}")
                    row = {
                        "driver": driver,
                        "round": index + 1,
                        "cell": cell,
                        "directory": name,
                        "adapter": result["adapter"],
                        "path_counts": result["path_counts"],
                    }
                    if args.phase == "timing":
                        row["timing"] = result["timing"][mode]
                    else:
                        row["combined_probe_evidence"] = result["combined_probe_evidence"]
                    report["runs"].append(row)
                    benchmark.save_json(output / "summary.json", report)
        if args.phase == "timing":
            for driver in args.drivers:
                report["groups"][driver] = grouped_timings([run for run in report["runs"] if run["driver"] == driver])
    finally:
        report["retained_project_copies"] = benchmark.clean_project_copies(projects)
        benchmark.save_json(output / "summary.json", report)


if __name__ == "__main__":
    main()
