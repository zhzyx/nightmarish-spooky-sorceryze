"""Run a main-window Forward+ GPUScene A/B capture on a Windows editor binary."""

import argparse
import collections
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

MODES = {"off": (False, False), "batch": (True, False), "cull": (False, True), "both": (True, True)}


def run(binary, output, driver, mode, scenario=None, repeat=0, audit=False, exposed=False, lod=False):
    batch, cull = MODES["both" if mode == "cpu" else mode]
    name = f"{driver}-{mode}-{scenario}-{repeat}" if scenario else f"{driver}-{mode}"
    if lod:
        name += "-lod"
    if exposed:
        name += "-exposed-bounds"
    report = output / (name + ("-audit.json" if audit else ".json"))
    env = os.environ.copy()
    env.pop("GODOT_GPU_SCENE_CPU_REFERENCE", None)
    if mode == "cpu":
        env["GODOT_GPU_SCENE_CPU_REFERENCE"] = "1"
    env.pop("GPU_SCENE_LOD", None)
    if lod:
        env["GPU_SCENE_LOD"] = "1"
    env.pop("GPU_SCENE_EXPOSED_BOUNDS", None)
    if exposed:
        env["GPU_SCENE_EXPOSED_BOUNDS"] = "1"
    env.pop("GPU_SCENE_BENCHMARK", None)
    env.pop("GODOT_GPU_SCENE_VERIFY", None)
    env["GPU_SCENE_REPORT"] = str(report)
    if scenario:
        env["GPU_SCENE_BENCHMARK"] = scenario
    if audit or not scenario:
        env["GODOT_GPU_SCENE_VERIFY"] = "1"
    screenshot = Path(str(report) + ".png")
    report.unlink(missing_ok=True)
    screenshot.unlink(missing_ok=True)
    with tempfile.TemporaryDirectory(prefix="godot-gpu-scene-", ignore_cleanup_errors=True) as temp:
        project = Path(temp)
        shutil.copyfile(Path(__file__).with_suffix(".gd"), project / "probe.gd")
        settings = f"""config_version=5
[application]
config/name="GPUScene verification"
[display]
window/size/viewport_width={960 if scenario else 256}
window/size/viewport_height={540 if scenario else 256}
window/vsync/vsync_mode=0
[rendering]
renderer/rendering_method="forward_plus"
renderer/forward_plus/gpu_scene_batching={str(batch).lower()}
renderer/forward_plus/gpu_scene_culling={str(cull).lower()}
"""
        (project / "project.godot").write_text(settings, encoding="utf-8")
        command = [
            str(binary),
            "--path",
            temp,
            "--rendering-method",
            "forward_plus",
            "--rendering-driver",
            driver,
            "--script",
            "res://probe.gd",
        ]
        started = datetime.now(timezone.utc).isoformat()
        with report.with_suffix(".log").open("wb") as log:
            subprocess.run(command, env=env, stdout=log, stderr=subprocess.STDOUT, check=True, timeout=180)
    finished = datetime.now(timezone.utc).isoformat()
    data = json.loads(report.read_text(encoding="utf-8"))
    if data["driver"] != driver or data["method"] != "forward_plus":
        raise ValueError(f"Wrong renderer in {report}: {data}")
    log_text = report.with_suffix(".log").read_text(encoding="utf-8", errors="replace")
    if re.search(r"(?m)^(?:SCRIPT )?ERROR:", log_text):
        raise ValueError(f"Engine errors in {report.with_suffix('.log')}")
    stats = re.findall(
        r"GPUScene verify: runs=(\d+) batches=(\d+) candidates=(\d+) visible=(\d+) draws=(\d+)", log_text
    )
    if lod:
        expected = {
            "near_base": "ffffff",
            "near_lod": "000000",
            "far_base": "000000",
            "far_lod": "ffffff",
            "mirrored_base": "000000",
            "mirrored_lod": "ffffff",
            "material_base": "000000",
            "material_lod": "00ff00",
        }
        if data["probes"] != expected or data["primitive_count"] != 5 or data["base_indices"] != 6:
            raise ValueError(f"Incorrect near/far LOD, winding or material in {report}: {data}")
        if (mode == "off" and stats) or (
            mode == "both" and (not stats or tuple(map(int, stats[-1])) != (4, 4, 4, 4, 4))
        ):
            raise ValueError(f"Incompatible LOD, winding or material draws were merged in {report}: {stats[-1:]}")
        return hashlib.sha256(screenshot.read_bytes()).hexdigest(), data
    if exposed:
        if mode == "off" and stats:
            raise ValueError(f"Disabled GPUScene unexpectedly submitted exposed surfaces in {report}")
        if data["update_status"] != 0 or (data["before"], data["after"], data["anchor"]) != (
            "000000",
            "ff00ff",
            "00ffff",
        ):
            raise ValueError(f"Incorrect exposed-vertex-buffer coverage in {report}: {data}")
        if mode == "both" and (not stats or tuple(map(int, stats[-1][2:4])) != (2, 2)):
            raise ValueError(f"Exposed vertex buffer was culled in {report}: {stats[-1:]}")
        return hashlib.sha256(screenshot.read_bytes()).hexdigest(), data
    if scenario:
        if audit:
            if ("GPUScene CPU reference" in log_text) != (mode == "cpu"):
                raise ValueError(f"Unexpected CPU/GPU execution route in {report}")
            if not stats:
                raise ValueError(f"Large scene did not enter GPUScene: {report}")
            runs, batches, candidates, visible, draws = map(int, stats[-1])
            expected = 10000 if scenario == "all" else 20000
            if candidates != expected or not (0 < batches <= runs and draws == batches):
                raise ValueError(f"Wrong large-scene counts in {report}: {stats[-1]}")
            if (scenario == "all" and visible != candidates) or (
                scenario == "partial" and not 0 < visible < candidates
            ):
                raise ValueError(f"Unexpected large-scene visibility in {report}: {stats[-1]}")
            data["gpu_scene"] = dict(zip(("runs", "batches", "candidates", "visible", "draws"), map(int, stats[-1])))
            report.write_text(json.dumps(data, indent=2), encoding="utf-8")
            return data
        if stats or len(data["samples"]) != 180 or data["nodes"] != 10000:
            raise ValueError(f"Invalid benchmark capture in {report}")
        data["process_started_utc"] = started
        data["process_finished_utc"] = finished
        report.write_text(json.dumps(data), encoding="utf-8")
        if any(not math.isfinite(v) or v <= 0 for row in data["samples"] for v in row):
            raise ValueError(f"Invalid timing sample in {report}")
        return data
    if mode == "off" and stats:
        raise ValueError("Disabled GPUScene unexpectedly submitted draws")
    if mode != "off":
        if not stats:
            raise ValueError(f"Missing real GPUScene draw diagnostics in {report}")
        runs, batches, candidates, visible, draws = map(int, stats[-1])
        if not (0 < batches <= runs and draws == batches and 0 < visible <= candidates):
            raise ValueError(f"Invalid submitted counts: {stats[-1]}")
        if batch and batches >= runs:
            raise ValueError(f"Cross-depth runs did not merge: {stats[-1]}")
        if not batch and batches != runs:
            raise ValueError(f"Culling also changed batch grouping: {stats[-1]}")
        if cull and candidates - visible != 2:
            raise ValueError(f"Expected two culled surfaces: {stats[-1]}")
        if not cull and candidates != visible:
            raise ValueError(f"Batch-only changed visible instance count: {stats[-1]}")
        data["gpu_scene"] = dict(zip(("runs", "batches", "candidates", "visible", "draws"), map(int, stats[-1])))
        report.write_text(json.dumps(data, indent=2), encoding="utf-8")
    pixels = [tuple(int(v[i : i + 2], 16) > 128 for i in (0, 2, 4)) for v in data["colors"].values()]
    histogram = collections.Counter(pixels)
    if histogram != {(True, False, False): 2, (False, True, False): 4, (False, False, True): 2, (True, True, False): 1}:
        raise ValueError(f"Unexpected fixture colors in {report}: {data['colors']}")
    green_shades = {v for k, v in data["colors"].items() if k.endswith(",0.0")}
    if len(green_shades) != 3:
        raise ValueError(f"The three original survivor ordinals were not exercised: {green_shades}")
    return hashlib.sha256(screenshot.read_bytes()).hexdigest(), data


def quantile(values, fraction):
    ordered = sorted(values)
    return ordered[math.ceil(len(ordered) * fraction) - 1]


def benchmark(binary, output, driver, repeats, scenarios):
    # Block sampling retains within-block frame correlation. Interleaved runs limit order bias.
    rng = random.Random(8417)
    summary_path = output / f"{driver}-benchmark-summary.json"
    summary = json.loads(summary_path.read_text(encoding="utf-8")) if summary_path.is_file() else {}
    for scenario in scenarios:
        gpu_audit = run(binary, output, driver, "both", scenario, audit=True)
        cpu_audit = run(binary, output, driver, "cpu", scenario, audit=True)
        if gpu_audit["gpu_scene"] != cpu_audit["gpu_scene"]:
            raise ValueError(f"CPU reference differs from GPU for {driver}/{scenario}")
        captures = {"off": [], "cpu": [], "both": []}
        for repeat in range(repeats):
            for mode in ("off", "cpu", "both") if repeat % 2 == 0 else ("both", "cpu", "off"):
                data = run(binary, output, driver, mode, scenario, repeat)
                captures[mode].append(data["samples"])
        metrics = {}
        for index, metric in enumerate(data["columns_ms"]):
            blocks = {}
            result = {}
            for mode, runs in captures.items():
                blocks[mode] = [
                    [row[index] for row in run[start : start + 15]] for run in runs for start in range(0, len(run), 15)
                ]
                values = [v for block in blocks[mode] for v in block]
                result[mode] = {"p50_ms": quantile(values, 0.5), "p95_ms": quantile(values, 0.95)}
            differences = {"both_minus_off": [], "both_minus_cpu": []}
            for _ in range(500):
                p95s = {}
                for mode, pool in blocks.items():
                    sample = [v for block in rng.choices(pool, k=len(pool)) for v in block]
                    p95s[mode] = quantile(sample, 0.95)
                differences["both_minus_off"].append(p95s["both"] - p95s["off"])
                differences["both_minus_cpu"].append(p95s["both"] - p95s["cpu"])
            result["p95_delta_ms_block_bootstrap_95pct"] = {
                key: [quantile(delta, 0.025), quantile(delta, 0.975)] for key, delta in differences.items()
            }
            metrics[metric] = result
        summary[scenario] = metrics
        print(driver, scenario, json.dumps(metrics), flush=True)
    summary_path.write_text(json.dumps(summary, indent=2), encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--drivers", nargs="+", choices=["vulkan", "d3d12"], default=["vulkan", "d3d12"])
    parser.add_argument(
        "--lod-only", action="store_true", help="Only verify real ArrayMesh near/far LOD selection and batch boundaries"
    )
    parser.add_argument("--baseline-only", action="store_true")
    parser.add_argument(
        "--benchmark", action="store_true", help="Run the 10k-node timing matrix without verification readback"
    )
    parser.add_argument("--scenarios", nargs="+", choices=["all", "partial"], default=["all", "partial"])
    parser.add_argument("--repeats", type=int, default=2, help="Benchmark process repetitions per mode and scenario")
    args = parser.parse_args()
    if args.repeats < 1 or (args.benchmark and args.baseline_only):
        parser.error("Specify positive repetitions and select either a baseline capture or a benchmark")
    args.output = args.output.resolve()
    args.output.mkdir(parents=True, exist_ok=True)
    for driver in args.drivers:
        if args.benchmark:
            benchmark(args.binary.resolve(), args.output, driver, args.repeats, args.scenarios)
            continue
        baseline, _ = run(args.binary.resolve(), args.output, driver, "off", lod=True)
        if not args.baseline_only:
            enabled, _ = run(args.binary.resolve(), args.output, driver, "both", lod=True)
            if enabled != baseline:
                raise ValueError(f"{driver} near/far LOD image differs from off")
        print(driver, "mesh LOD", baseline, flush=True)
        if args.lod_only:
            continue
        baseline = None
        for mode in ["off"] if args.baseline_only else MODES:
            digest, data = run(args.binary.resolve(), args.output, driver, mode)
            print(
                driver,
                mode,
                data["gpu"],
                digest,
                "viewport_draws",
                data["draws"],
                "viewport_primitives",
                data["primitives"],
                "gpu_scene",
                data.get("gpu_scene"),
                flush=True,
            )
            if baseline is None:
                baseline = digest
            elif baseline != digest:
                raise ValueError(f"{driver}/{mode} image differs from off")
        baseline, _ = run(args.binary.resolve(), args.output, driver, "off", exposed=True)
        if not args.baseline_only:
            enabled, _ = run(args.binary.resolve(), args.output, driver, "both", exposed=True)
            if enabled != baseline:
                raise ValueError(f"{driver} exposed-bounds image differs from off")
        print(driver, "exposed bounds", baseline, flush=True)


if __name__ == "__main__":
    main()
