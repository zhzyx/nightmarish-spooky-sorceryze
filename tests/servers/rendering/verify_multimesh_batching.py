"""Compare cross-resource MultiMesh draws against the same scene on the native submission path."""

import argparse
import hashlib
import json
import os
import re
import shutil
import statistics
import subprocess
import tempfile
from pathlib import Path

from verify_multimesh_instance_culling import ERROR, pixels

CASES = (
    "direct",
    "culling",
    "hzb",
    "lod",
    "nonindexed",
    "shadow",
    "mixed",
    "external",
    "overlap",
    "zero",
    "multi",
    "distance",
    "ranges",
    "lod-only",
    "transparent",
)
SUBMITTED = re.compile(
    r"MultiMesh batch submitted pass=(\d+) owners=(\d+) draws=(\d+) source_instances=(\d+) indirect=(\d+)"
)
COUNTS = re.compile(r"MultiMesh batch GPU pass=0 counts=([0-9,]+)")


def launch(binary, out, driver, case, enabled, repeat=None):
    name = f"{driver}-{case}-{'on' if enabled else 'off'}"
    if repeat is not None:
        name += f"-r{repeat}"
    prefix = out / name

    def flag(value):
        return str(bool(value)).lower()

    with tempfile.TemporaryDirectory(prefix="mm-batch-", ignore_cleanup_errors=True) as tmp:
        project = Path(tmp)
        (project / "project.godot").write_text(
            f"""config_version=5
[application]
config/name="MultiMesh batching"
[display]
window/size/viewport_width=640
window/size/viewport_height=360
window/vsync/vsync_mode=0
[rendering]
renderer/rendering_method="forward_plus"
renderer/forward_plus/multimesh_batching={flag(enabled)}
renderer/forward_plus/multimesh_gpu_lod={flag(case in ("lod", "lod-only", "overlap", "ranges", "bench-lod"))}
renderer/forward_plus/multimesh_gpu_culling={flag(case in ("lod", "culling", "hzb", "nonindexed", "overlap", "zero", "distance", "ranges", "bench-lod"))}
renderer/forward_plus/gpu_scene_hzb={flag(case == "hzb")}
renderer/forward_plus/multimesh_instance_cull_distance={10.0 if case == "distance" else 0.0}
renderer/forward_plus/gpu_scene_batching={flag(case == "multi")}
renderer/forward_plus/gpu_scene_culling={flag(case == "multi")}
driver/depth_prepass/enable=true
""",
            encoding="utf8",
        )
        shutil.copyfile(Path(__file__).with_suffix(".gd"), project / "verify.gd")
        env = dict(
            os.environ,
            MM_BATCH_OUTPUT=str(prefix),
            MM_BATCH_CASE=case,
            GODOT_GPU_SCENE_VERIFY="0" if repeat is not None else "1",
        )
        with prefix.with_suffix(".log").open("wb") as log:
            subprocess.run(
                [
                    str(binary),
                    "--path",
                    tmp,
                    "--rendering-method",
                    "forward_plus",
                    "--rendering-driver",
                    driver,
                    "--script",
                    "res://verify.gd",
                ],
                env=env,
                stdout=log,
                stderr=subprocess.STDOUT,
                timeout=90,
                check=True,
            )
    log = prefix.with_suffix(".log").read_text(encoding="utf8", errors="replace")
    if f"BATCH_DONE {driver}" not in log or ERROR.search(log):
        raise RuntimeError(f"Render failed. See {prefix}.log")
    return prefix, log


def compare(binary, out, driver, case):
    a, baseline = launch(binary, out, driver, case, False)
    b, log = launch(binary, out, driver, case, True)
    labels = ("initial", "edited", "recreated")
    if case == "external":
        labels = ("initial", "rdedit", "edited", "recreated")
    if case == "zero":
        labels += ("empty",)
    diffs = {label: pixels(f"{a}-{label}.png", f"{b}-{label}.png") for label in labels}
    changed = [pixels(f"{a}-{x}.png", f"{a}-{y}.png") for x, y in zip(labels, labels[1:])]
    draws = sorted(set(tuple(map(int, row)) for row in SUBMITTED.findall(log)))
    gpu = sorted(set(tuple(map(int, row.split(","))) for row in COUNTS.findall(log)))

    def info(text):
        return dict((k, int(v)) for k, v in re.findall(r"BATCH_FRAME (\w+) calls=(\d+)", text))

    ref_calls, batch_calls = info(baseline), info(log)
    if any(diffs.values()) or not all(changed) or SUBMITTED.search(baseline):
        raise AssertionError(f"{case} pixels={diffs}, image changes={changed}")
    if case == "transparent":
        if draws or batch_calls != ref_calls:
            raise AssertionError(f"Transparent ordering changed: {draws}")
    elif case == "overlap":
        if batch_calls["initial"] != ref_calls["initial"] or any(d > 1 for _, _, d, *_ in draws):
            raise AssertionError(f"Overlapping multi-LOD groups changed order: {draws}")
    elif case != "mixed":
        levels = 3 if case in ("lod", "ranges", "lod-only") else 1
        if not any(p == 0 and n == 6 and d == levels and count == 72 for p, n, d, count, _ in draws):
            raise AssertionError(f"{case} initial six owners missing: {draws}")
        if batch_calls["initial"] >= ref_calls["initial"]:
            raise AssertionError(f"{case} viewport calls {ref_calls} -> {batch_calls}")
    elif batch_calls["initial"] < 4 or any(n > 4 for _, n, *_ in draws):
        raise AssertionError(f"Incompatible surfaces merged: {draws}")
    if case in ("culling", "nonindexed") and (54,) not in gpu:
        raise AssertionError(f"Expected 54 of 72 in the merged command: {gpu}")
    if case == "hzb" and ((54,) in gpu or not gpu or max(map(sum, gpu)) >= 54 or "phase=hzb" not in log):
        raise AssertionError(f"Missing occlusion witness: {gpu}")
    if case == "lod" and not any(sum(row) == 54 and min(row) > 0 for row in gpu):
        raise AssertionError(f"Missing visible LOD counts: {gpu}")
    if case == "zero" and ((45,) not in gpu or (0,) not in gpu):
        raise AssertionError(f"Missing zero-survivor owner or empty group: {gpu}")
    if case == "distance" and (18,) not in gpu:
        raise AssertionError(f"Expected 18 survivors within 10 world units: {gpu}")
    if case == "lod-only" and not any(sum(row) == 72 and min(row) > 0 for row in gpu):
        raise AssertionError(f"LOD-only submission lost source instances: {gpu}")
    if case == "ranges" and (24, 24, 24) not in gpu:
        raise AssertionError(f"Separate owner LOD ranges failed to merge: {gpu}")
    if case == "direct" and "reuse=direct pass=0 owners=6" not in log:
        raise AssertionError("Static direct draw did not reuse its transform table")
    if case in ("lod", "culling") and (
        "reuse=depth pass=0 owners=6" not in log or "reuse=payload pass=3 owners=6" not in log
    ):
        raise AssertionError("Missing depth-to-color command reuse or cross-frame transform reuse")
    if case == "hzb" and "reuse=depth pass=0 owners=6" in log:
        raise AssertionError("Refined HZB color pass used depth-only visibility")
    if case == "shadow" and not any(p == 1 for p, *_ in draws):
        raise AssertionError(f"No shadow submission: {draws}")
    return dict(
        differing_pixels=diffs,
        changed_reference_pixels=changed,
        baseline_calls=ref_calls,
        batched_calls=batch_calls,
        submitted=draws,
        merged_color_gpu_counts=gpu,
    )


def bench(binary, out, driver, case, repeats):
    timings = {False: [], True: []}
    calls = {}
    for r in range(repeats):
        for enabled in (False, True) if r % 2 == 0 else (True, False):
            _, log = launch(binary, out, driver, case, enabled, r)
            samples = json.loads(next(line[12:] for line in log.splitlines() if line.startswith("BATCH_BENCH ")))
            calls["on" if enabled else "off"] = int(re.search(r"BATCH_BENCH_CALLS (\d+)", log)[1])
            if len(samples) != 120 or any(min(row) <= 0 for row in samples):
                raise AssertionError("Invalid viewport timing samples")
            timings[enabled].append([statistics.median(col) for col in zip(*samples)])
    if calls["on"] >= calls["off"]:
        raise AssertionError(f"Benchmark draws {calls}")
    return {"off": timings[False], "on": timings[True], "color_draws": calls}


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--drivers", nargs="+", default=["vulkan", "d3d12"])
    parser.add_argument("--cases", nargs="+", choices=CASES, default=CASES)
    parser.add_argument("--bench", type=int, default=0)
    args = parser.parse_args()
    binary, out = args.binary.resolve(), args.output.resolve()
    out.mkdir(parents=True, exist_ok=True)
    drivers: dict[str, dict[str, object]] = {}
    results = {"binary_sha256": hashlib.sha256(binary.read_bytes()).hexdigest(), "drivers": drivers}
    for driver in args.drivers:
        drivers[driver] = {}
        for case in args.cases:
            result = compare(binary, out, driver, case)
            drivers[driver][case] = result
            print(driver, case, result["baseline_calls"], result["batched_calls"], flush=True)
        if args.bench:
            drivers[driver]["bench_cpu_gpu_ms"] = {
                case: bench(binary, out, driver, case, args.bench) for case in ("bench", "bench-lod")
            }
    (out / "results.json").write_text(json.dumps(results, indent=2) + "\n", encoding="utf8")
