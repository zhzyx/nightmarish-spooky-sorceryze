"""Compare single-surface resident culling, ordinary batching, and the legacy Forward+ path."""

import argparse
import hashlib
import json
import math
import os
import random
import re
import shutil
import subprocess
import tempfile
from datetime import datetime, timezone
from pathlib import Path

STAGES = ("created", "steady", "moved", "hidden", "deleted", "replaced", "camera2", "restored")
MODES = ("off", "batch", "resident")
RESIDENT_MODES = ("resident_only", "resident")


def launch(binary, output, driver, mode, fixture, repeat=0):
    name = f"{driver}-{mode}-{fixture}-{repeat}"
    path = output / (name + ".json")
    path.unlink(missing_ok=True)
    for stage in (*STAGES, "fallback", "initial-left", "initial-right", "transferred-left", "transferred-right"):
        Path(str(path) + f".{stage}.png").unlink(missing_ok=True)
    env = os.environ.copy()
    for flag in ("GODOT_GPU_SCENE_CPU_REFERENCE", "GODOT_GPU_SCENE_VERIFY"):
        env.pop(flag, None)
    env.update(GPU_SCENE_RESIDENT_REPORT=str(path), GPU_SCENE_RESIDENT_FIXTURE=fixture)
    if fixture != "timed":
        env["GODOT_GPU_SCENE_VERIFY"] = "1"
    benchmarking = fixture in ("audit", "timed")
    project_settings = f"""config_version=5
[application]
config/name="GPUScene resident verification"
[display]
window/size/viewport_width={960 if benchmarking else 256}
window/size/viewport_height={540 if benchmarking else 256}
window/vsync/vsync_mode=0
[rendering]
renderer/rendering_method="forward_plus"
driver/depth_prepass/enable=false
renderer/forward_plus/gpu_scene_batching={str(mode in ("batch", "resident")).lower()}
renderer/forward_plus/gpu_scene_culling=false
renderer/forward_plus/gpu_scene_resident_culling={str(mode in RESIDENT_MODES).lower()}
occlusion_culling/use_occlusion_culling=false
"""
    with tempfile.TemporaryDirectory(prefix="godot-resident-probe-", ignore_cleanup_errors=True) as tmp:
        project = Path(tmp)
        (project / "project.godot").write_text(project_settings, encoding="utf-8")
        shutil.copyfile(Path(__file__).with_suffix(".gd"), project / "probe.gd")
        command = [
            str(binary),
            "--path",
            tmp,
            "--rendering-method",
            "forward_plus",
            "--rendering-driver",
            driver,
            "--script",
            "res://probe.gd",
        ]
        started = datetime.now(timezone.utc)
        with path.with_suffix(".log").open("wb") as log:
            subprocess.run(command, env=env, stdout=log, stderr=subprocess.STDOUT, check=True, timeout=120)
        finished = datetime.now(timezone.utc)
    log_text = path.with_suffix(".log").read_text(encoding="utf-8", errors="replace")
    if re.search(r"(?m)^(?:SCRIPT )?ERROR:", log_text):
        raise ValueError(f"Engine error in {path.with_suffix('.log')}")
    data = json.loads(path.read_text(encoding="utf-8"))
    if data["driver"] != driver or data["method"] != "forward_plus" or data["fixture"] != fixture:
        raise ValueError(f"Wrong execution route in {path}: {data}")
    data["started_utc"] = started.isoformat()
    data["finished_utc"] = finished.isoformat()
    return path, data, log_text


def resident_stats(log):
    return [
        dict((key, int(value)) for key, value in re.findall(r"(\w+)=(\d+)", row))
        for row in re.findall(r"(?im)^GPUScene resident:\s+candidates=\d+[^\r\n]*", log)
    ]


def check_pixels(stage, probes):
    if stage == "camera2":
        expected = {"moving_new": "ff00ff"}
    else:
        expected = {"near": "ff0000", "far": "0000ff", "boundary": "ffffff"}
        expected.update({
            "moving_old": "ff00ff" if stage in ("created", "steady", "restored") else "000000",
            "hidden": "00ff00" if stage in ("created", "steady", "moved", "restored") else "000000",
            "removed": "00ffff" if stage in ("created", "steady", "moved", "hidden") else "000000",
            "replacement": "ffff00" if stage in ("replaced", "restored") else "000000",
        })
    if expected != probes:
        raise ValueError(f"Incorrect probe colors in {stage}: {probes}, expected {expected}")


def capture(binary, output, driver, mode):
    path, data, log = launch(binary, output, driver, mode, "correctness")
    digests = {}
    stages = {}
    for stage in STAGES:
        check_pixels(stage, data["stages"][stage])
        png = Path(str(path) + f".{stage}.png")
        digests[stage] = hashlib.sha256(png.read_bytes()).hexdigest()
        section = log.split(f"RESIDENT_STAGE_BEGIN {stage}\n", 1)[1].split(f"RESIDENT_STAGE_END {stage}\n", 1)[0]
        rows = resident_stats(section)
        if mode in RESIDENT_MODES and stage in ("created", "steady", "restored"):
            if not rows or rows[-1]["candidates"] <= rows[-1]["visible"]:
                raise ValueError(
                    f"Resident route did not reject off-screen members of intersecting cells in {stage}: {rows[-1:]}"
                )
        if (
            stage == "steady"
            and mode in RESIDENT_MODES
            and any(row["dirty"] != 0 or row["draw_bytes"] != 0 for row in rows)
        ):
            raise ValueError(f"Static frames uploaded resident data again: {rows}")
        if mode not in RESIDENT_MODES and rows:
            raise ValueError(f"Disabled resident route submitted geometry in {stage}")
        stages[stage] = rows
    if mode in RESIDENT_MODES and not any(row["dirty"] > 0 for rows in stages.values() for row in rows):
        raise ValueError("No changed resident bounds were uploaded across the lifecycle fixture")
    if digests["created"] != digests["steady"] or digests["replaced"] == digests["restored"]:
        raise ValueError("Static frames differed or restoring moved/hidden geometry had no effect")
    data.update(png_sha256=digests, resident_stats=stages)
    path.write_text(json.dumps(data, indent=2), encoding="utf-8")
    return digests


def check_fallback(binary, output, driver, mode):
    path, data, log = launch(binary, output, driver, mode, "fallback")
    settled = log.split("RESIDENT_STAGE_BEGIN fallback\n", 1)[1].split("RESIDENT_STAGE_END fallback\n", 1)[0]
    if resident_stats(settled) or sorted(data["probes"][:2]) != ["0000ff", "ffff00"] or data["probes"][2] != "ffffff":
        raise ValueError(f"Expected whole-view fallback preserving material INSTANCE_ID in {path}: {data}")
    digest = hashlib.sha256(Path(str(path) + ".fallback.png").read_bytes()).hexdigest()
    data["png_sha256"] = digest
    path.write_text(json.dumps(data, indent=2), encoding="utf-8")
    return digest


def check_two_views(binary, output, driver, mode):
    path, data, log = launch(binary, output, driver, mode, "views")
    expected = {
        "initial": {
            "left_-1.0": "000000",
            "left_1.0": "ff0000",
            "left_4.1": "ffffff",
            "right_-1.0": "000000",
            "right_1.0": "00ff00",
            "right_4.1": "ffffff",
        },
        "transferred": {
            "left_-1.0": "000000",
            "left_1.0": "000000",
            "left_4.1": "ffffff",
            "right_-1.0": "ff0000",
            "right_1.0": "00ff00",
            "right_4.1": "ffffff",
        },
    }
    for stage, probes in expected.items():
        if data[stage] != probes:
            raise ValueError(f"SubViewport isolation failed for {path}/{stage}: {data[stage]}")
    rows = resident_stats(log)
    observed = {(row["candidates"], row["visible"]) for row in rows}
    if mode in RESIDENT_MODES and not {(13, 5), (12, 4), (14, 6)}.issubset(observed):
        raise ValueError(f"Both views must use the resident route before and after transfer: {path}, {observed}")
    if mode == "off" and rows:
        raise ValueError(f"Disabled resident route unexpectedly submitted a shared-world viewport: {path}")
    digests = {
        f"{stage}-{view}": hashlib.sha256(Path(f"{path}.{stage}-{view}.png").read_bytes()).hexdigest()
        for stage in expected
        for view in ("left", "right")
    }
    data.update(png_sha256=digests, resident_stats=rows)
    path.write_text(json.dumps(data, indent=2), encoding="utf-8")
    return digests


def percentile(values, quantile):
    values = sorted(values)
    return values[math.ceil(len(values) * quantile) - 1]


def benchmark(binary, output, driver, repeats):
    expected_visible = None
    for mode in MODES:
        audit_path, audit, log = launch(binary, output, driver, mode, "audit")
        rows = resident_stats(log)
        if mode == "off":
            expected_visible, remainder = divmod(audit["viewport_primitives"], 12)
            if remainder:
                raise ValueError(f"Non-box primitives in the legacy comparison: {audit_path}")
        if mode == "resident":
            if (
                not rows
                or not (0 < rows[-1]["visible"] < rows[-1]["candidates"] <= 10000)
                or rows[-1]["dirty"] != 0
                or rows[-1]["draw_bytes"] != 0
                or rows[-1]["visible"] != expected_visible
            ):
                raise ValueError(f"Wrong 10k-node resident route in {audit_path}: {rows[-1:]}")
        elif rows or audit["viewport_primitives"] // 12 not in range(1, 10000):
            raise ValueError(f"Invalid ordinary culling comparison in {audit_path}")
        if mode == "batch" and "GPUScene verify:" not in log:
            raise ValueError(f"Batch-only comparison missed the batching route in {audit_path}")
        audit["resident_stats"] = rows
        audit_path.write_text(json.dumps(audit, indent=2), encoding="utf-8")
    measurements = {mode: [] for mode in MODES}
    for repeat in range(repeats):
        order = MODES if repeat % 2 == 0 else reversed(MODES)
        for mode in order:
            path, data, log = launch(binary, output, driver, mode, "timed", repeat)
            samples = data["samples"]
            if (
                resident_stats(log)
                or data["nodes"] != 10000
                or len(samples) != 180
                or any(not math.isfinite(v) or v <= 0 for row in samples for v in row)
            ):
                raise ValueError(f"Invalid timing capture: {path}")
            measurements[mode].extend(samples)
            path.write_text(json.dumps(data), encoding="utf-8")
    summary = {}
    rng = random.Random(54091)
    for index, metric in enumerate(("cpu_render", "gpu_viewport", "frame_interval")):
        summary[metric] = {}
        blocks = {}
        for mode, samples in measurements.items():
            values = [row[index] for row in samples]
            summary[metric][mode] = {"p50_ms": percentile(values, 0.5), "p95_ms": percentile(values, 0.95)}
            blocks[mode] = [values[i : i + 15] for i in range(0, len(values), 15)]
        # Per-process sample counts are divisible by 15, so no block crosses a process boundary.
        deltas = {"off": [], "batch": []}
        for _ in range(500):
            p95 = {
                mode: percentile([v for b in rng.choices(pool, k=len(pool)) for v in b], 0.95)
                for mode, pool in blocks.items()
            }
            for baseline in deltas:
                deltas[baseline].append(p95["resident"] - p95[baseline])
        summary[metric]["resident_minus_baseline_p95_ms_block_bootstrap_95pct"] = {
            baseline: [percentile(values, 0.025), percentile(values, 0.975)] for baseline, values in deltas.items()
        }
    (output / f"{driver}-resident-benchmark-summary.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
    print(driver, "timings", json.dumps(summary), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--drivers", choices=["vulkan", "d3d12"], nargs="+", default=["vulkan", "d3d12"])
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--baseline-only", action="store_true")
    action.add_argument("--benchmark", action="store_true")
    parser.add_argument("--repeats", default=2, type=int)
    args = parser.parse_args()
    if args.repeats < 1:
        parser.error("repeats must be positive")
    binary, output = args.binary.resolve(), args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    for driver in args.drivers:
        if args.benchmark:
            benchmark(binary, output, driver, args.repeats)
            continue
        baseline = capture(binary, output, driver, "off")
        fallback = check_fallback(binary, output, driver, "off")
        views = check_two_views(binary, output, driver, "off")
        for mode in () if args.baseline_only else RESIDENT_MODES:
            actual = capture(binary, output, driver, mode)
            guarded = check_fallback(binary, output, driver, mode)
            if check_two_views(binary, output, driver, mode) != views:
                raise ValueError(f"Shared-world SubViewport images differ from legacy on {driver}")
            if guarded != fallback:
                raise ValueError(f"INSTANCE_ID fallback image differs from legacy on {driver}")
            if actual != baseline:
                raise ValueError(
                    f"Resident images differ from legacy: {[k for k in STAGES if actual[k] != baseline[k]]}"
                )
        print(driver, "verified stages", ", ".join(STAGES), flush=True)


if __name__ == "__main__":
    main()
