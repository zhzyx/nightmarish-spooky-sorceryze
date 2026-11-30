"""Compare real Forward+ warehouse frames and paired timings. Requires Python 3.11+ and Pillow."""

import argparse
import hashlib
import json
import math
import os
import re
import shutil
import statistics
import subprocess
import tempfile
from functools import lru_cache
from pathlib import Path

from PIL import Image, ImageChops

EXPECTED = {
    "closed": ("ff00ff", "0000ff"),
    "opened": ("ff00ff", "ff0000"),
    "removed": ("ff00ff", "000000"),
    "replaced": ("ff00ff", "ffff00"),
    "closed_again": ("ff00ff", "0000ff"),
    "camera_cut": ("00ffff", "0000ff"),
    "two_east": ("00ffff", "0000ff"),
    "two_west": ("ff00ff", "0000ff"),
    "two_east_open": ("00ffff", "00ff00"),
    "two_west_resized": ("ff00ff", "ffff00"),
}
SETTINGS = {
    "a_legacy": (True, False, False, False),
    "a_frustum": (True, True, False, False),
    "a_hzb": (True, True, False, True),
    "b_legacy": (False, False, False, False),
    "b_frustum": (False, False, True, False),
    "b_split": (False, False, True, True),
    "b_hzb": (False, False, True, True),
}
FIELDS = ("cpu_render_ms", "gpu_viewport_ms", "frame_ms")


@lru_cache(maxsize=4)
def binary_digest(binary, mtime_ns):
    with binary.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def launch(
    binary,
    output,
    driver,
    mode,
    fixture="correctness",
    witness="color",
    repeat=0,
    vertex_stress=False,
    extra_rendering_settings="",
    closed_only=False,
    ignore_occlusion=False,
):
    prepass, transient, resident, hzb = SETTINGS[mode]
    name = f"{driver}-{mode}-{fixture}-{witness}-{repeat}"
    path = output / f"{name}.json"
    path.unlink(missing_ok=True)
    width, height = (511, 289) if fixture == "correctness" else (960, 540)
    settings = f"""config_version=5
[application]
config/name="Forward+ warehouse HZB"
[display]
window/size/viewport_width={width}
window/size/viewport_height={height}
window/vsync/vsync_mode=0
[rendering]
renderer/rendering_method="forward_plus"
driver/depth_prepass/enable={str(prepass).lower()}
renderer/forward_plus/gpu_scene_batching={str(transient or resident).lower()}
renderer/forward_plus/gpu_scene_culling={str(transient).lower()}
renderer/forward_plus/gpu_scene_resident_culling={str(resident).lower()}
renderer/forward_plus/gpu_scene_hzb={str(hzb).lower()}
occlusion_culling/use_occlusion_culling=false
{extra_rendering_settings}
"""
    env = os.environ.copy()
    for key in ("GODOT_GPU_SCENE_CPU_REFERENCE", "GODOT_GPU_SCENE_VERIFY", "GODOT_GPU_SCENE_HZB_SPLIT_ONLY"):
        env.pop(key, None)
    env.update(
        HZB_REPORT=str(path), HZB_FIXTURE=fixture, HZB_WITNESS=witness, HZB_VERTEX_STRESS=str(int(vertex_stress))
    )
    env.update(HZB_CLOSED_ONLY=str(int(closed_only)), HZB_IGNORE_OCCLUSION=str(int(ignore_occlusion)))
    if mode == "b_split":
        env["GODOT_GPU_SCENE_HZB_SPLIT_ONLY"] = "1"
    if fixture == "correctness":
        env["GODOT_GPU_SCENE_VERIFY"] = "1"
    with tempfile.TemporaryDirectory(prefix="warehouse-hzb-", ignore_cleanup_errors=True) as tmp:
        project = Path(tmp)
        (project / "project.godot").write_text(settings, encoding="utf8")
        shutil.copyfile(Path(__file__).with_suffix(".gd"), project / "warehouse.gd")
        command = [
            str(binary),
            "--path",
            tmp,
            "--rendering-method",
            "forward_plus",
            "--rendering-driver",
            driver,
            "--script",
            "res://warehouse.gd",
        ]
        if fixture == "profile":
            command.append("--gpu-profile")
        with path.with_suffix(".log").open("wb") as log:
            subprocess.run(command, env=env, stdout=log, stderr=subprocess.STDOUT, timeout=180, check=True)
    log = path.with_suffix(".log").read_text(encoding="utf8", errors="replace")
    if re.search(r"(?im)^(?:(?:SCRIPT|SHADER|USER) )?ERROR:", log):
        raise ValueError(f"Engine error in {path.with_suffix('.log')}")
    data = json.loads(path.read_text(encoding="utf8"))
    if (data["driver"], data["method"], data["cargo"], data["cargo_triangles"]) != (
        driver,
        "forward_plus",
        1024,
        3072 if vertex_stress else 12,
    ):
        raise ValueError(f"Unexpected execution route in {path}")
    data["sha256"] = binary_digest(binary, binary.stat().st_mtime_ns)
    path.write_text(json.dumps(data, separators=(",", ":")), encoding="utf8")
    print(name, data["gpu"], flush=True)
    return path, data, log


def compare_images(reference, actual):
    with Image.open(reference) as before, Image.open(actual) as after:
        if before.size != after.size:
            raise ValueError(f"Image size changed: {reference} {actual}")
        delta = ImageChops.difference(before.convert("RGB"), after.convert("RGB"))
        if delta.getbbox():
            path = actual.with_suffix(".diff.png")
            delta.save(path)
            raise ValueError(f"Pixel difference spans {delta.getbbox()} in {actual}, see {path}")


def audit_visibility(mode, log, path):
    tokens = {}
    for line in log.splitlines():
        if line.startswith("GPUScene HZB:"):
            row = dict(re.findall(r"(\w+)=(\w+)", line))
            if row["route"] != mode[0].upper():
                raise ValueError(f"Unexpected HZB route in {path}: {row}")
            tokens.setdefault(row["token"], {})[row["phase"]] = row
    enabled = mode.endswith("_hzb")
    if not enabled and mode != "b_split":
        if tokens:
            raise ValueError(f"HZB unexpectedly active in {path}")
        return None
    rejected = []
    prefixes = []
    for rows in tokens.values():
        if set(rows) != {"frustum", "draw"}:
            continue  # Asynchronous diagnostics may still be in flight when the process quits.
        before, after = rows["frustum"], rows["draw"]
        prefix = int(before["prefix"])
        difference = int(before["visible"]) - prefix - int(after["visible"])
        if before["active"] != after["active"] or difference < 0:
            raise ValueError(f"Inconsistent HZB visibility in {path}: {rows}")
        if before["active"] == "1":
            if not enabled:
                raise ValueError(f"Split-only unexpectedly enabled HZB in {path}")
            rejected.append(difference)
        elif difference:
            raise ValueError(f"Split fallback lost a frustum-visible instance in {path}: {rows}")
        prefixes.append(prefix)
    if enabled and (not rejected or max(rejected) <= 0):
        raise ValueError(f"Missing independently observed HZB rejection in {path}")
    if mode.startswith("b_") and (not prefixes or max(prefixes) <= 0):
        raise ValueError(f"Resident prefix unobserved in {path}")
    return {"tokens": len(prefixes), "active_tokens": len(rejected), "max_rejected": max(rejected, default=0)}


def correctness(binary, output, driver, modes, vertex_stress=False):
    summary = {}
    expected = {"closed": EXPECTED["closed"]} if vertex_stress else EXPECTED
    for mode in modes:
        for witness in ("color",) if vertex_stress else ("color", "depth"):
            path, data, log = launch(binary, output, driver, mode, witness=witness, vertex_stress=vertex_stress)
            if set(data["stages"]) != set(expected):
                raise ValueError(f"Incomplete captures in {path}")
            reference_mode = mode[0] + ("_frustum" if vertex_stress else "_legacy")
            baseline = output / f"{driver}-{reference_mode}-correctness-{witness}-0.json"
            if json.loads(baseline.read_text(encoding="utf8")).get("sha256") != data["sha256"]:
                raise ValueError(f"Baseline from another binary in {baseline}")
            for stage, colors in expected.items():
                probes = data["stages"][stage]["probes"]
                if witness == "color" and (probes["gap"], probes["door"]) != colors:
                    raise ValueError(f"{path} {stage}: expected {colors}, got {probes}")
                if baseline != path:
                    compare_images(Path(f"{baseline}.{stage}.png"), Path(f"{path}.{stage}.png"))
            if witness == "depth":
                depths = {stage: frame["probes"] for stage, frame in data["stages"].items()}
                if (
                    depths["closed"]["door"] == depths["opened"]["door"]
                    or depths["removed"]["door"] != "000000"
                    or depths["opened"]["door"] != depths["opened"]["gap"]
                ):
                    raise ValueError(f"Unresponsive visible-fragment depth witness in {path}")
            visibility = audit_visibility(mode, log, path)
            if visibility:
                summary[f"{mode}-{witness}"] = visibility
    for mode in ("a_hzb", "b_hzb"):
        if mode not in modes or vertex_stress:
            continue
        base_path, _, base_log = launch(binary, output, driver, mode, repeat=100, closed_only=True)
        ignore_path, _, ignore_log = launch(
            binary, output, driver, mode, repeat=101, closed_only=True, ignore_occlusion=True
        )
        compare_images(Path(f"{base_path}.closed.png"), Path(f"{ignore_path}.closed.png"))
        normal_count = audit_visibility(mode, base_log, base_path)["max_rejected"]
        ignore_count = audit_visibility(mode, ignore_log, ignore_path)["max_rejected"]
        if normal_count - ignore_count != 1:
            raise ValueError(
                f"Expected the opt-out to retain one occluded instance in {mode}: {normal_count}, {ignore_count}"
            )
        summary[f"{mode}-ignore-occlusion"] = {"rejected": normal_count, "rejected_with_opt_out": ignore_count}
    return summary


def percentile(values, q):
    ordered = sorted(values)
    index = q * (len(ordered) - 1)
    lower = math.floor(index)
    return ordered[lower] + (ordered[math.ceil(index)] - ordered[lower]) * (index - lower)


def timing(binary, output, driver, repeats, vertex_stress=False, split_only=False):
    summary = {}
    for route in ("b",) if split_only else ("a", "b"):
        for fixture in ("timed_dense",) if vertex_stress or split_only else ("timed_dense", "timed_open"):
            pairs = []
            for r in range(repeats):
                pair = {}
                cases = [route + "_frustum", route + ("_split" if split_only else "_hzb")]
                for mode in cases if r % 2 == 0 else reversed(cases):
                    _, data, _ = launch(binary, output, driver, mode, fixture, repeat=r, vertex_stress=vertex_stress)
                    samples = data["samples"]
                    if len(samples) != 120 or any(not math.isfinite(v) or v <= 0 for row in samples for v in row):
                        raise ValueError(f"Invalid timing samples for {driver}/{mode}/{fixture}")
                    pair[mode] = {
                        key: {f"p{q}": percentile([s[i] for s in samples], q / 100) for q in (50, 95, 99)}
                        for i, key in enumerate(FIELDS)
                    }
                pairs.append(pair)
            delta = {
                k: {
                    p: statistics.median(pair[cases[1]][k][p] - pair[cases[0]][k][p] for pair in pairs)
                    for p in ("p50", "p95", "p99")
                }
                for k in FIELDS
            }
            spread = {}
            for metric in FIELDS:
                deltas = [pair[cases[1]][metric]["p95"] - pair[cases[0]][metric]["p95"] for pair in pairs]
                spread[metric] = [min(deltas), max(deltas)]
            summary[f"{route}-{fixture}"] = {
                "runs": pairs,
                "median_paired_delta_ms": delta,
                "p95_delta_range_across_independent_pairs_ms": spread,
            }
    return summary


def profile(binary, output, driver, modes):
    result = {}
    for mode in modes:
        path, data, _ = launch(binary, output, driver, mode, fixture="profile")
        frames = list(data["profiles_ms"].values())
        if len(frames) < 10 or (mode.endswith("_hzb") and not any("GPUScene HZB Cull" in row for row in frames)):
            raise ValueError(f"Missing GPU profile samples in {path}")
        result[mode] = {
            key: statistics.median(row[key] for row in frames if key in row) for key in sorted(set().union(*frames))
        }
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--drivers", choices=("vulkan", "d3d12"), nargs="+", default=("vulkan", "d3d12"))
    parser.add_argument("--modes", choices=tuple(SETTINGS), nargs="+", default=tuple(SETTINGS))
    actions = parser.add_mutually_exclusive_group()
    actions.add_argument("--timing", action="store_true")
    actions.add_argument(
        "--split-timing", action="store_true", help="Measure closed-room B split-only against intact B frustum"
    )
    actions.add_argument("--profile", action="store_true")
    parser.add_argument("--repeats", type=int, default=6)
    parser.add_argument(
        "--vertex-stress", action="store_true", help="Use 3072 triangles per crate in the closed warehouse"
    )
    args = parser.parse_args()
    if args.repeats < 1:
        parser.error("--repeats must be positive")
    binary, output = args.binary.resolve(), args.output.resolve()
    if args.vertex_stress:
        output = output / "vertex-stress"
        if args.profile or args.split_timing:
            parser.error("vertex stress supports correctness and paired timing")
        args.modes = ("a_frustum", "a_hzb", "b_frustum", "b_hzb")
    if args.split_timing:
        output = output / "split-timing"
    output.mkdir(parents=True, exist_ok=True)
    digest = binary_digest(binary, binary.stat().st_mtime_ns)
    for driver in args.drivers:
        if args.timing or args.split_timing:
            label, results = (
                "timing",
                timing(binary, output, driver, args.repeats, args.vertex_stress, args.split_timing),
            )
        elif args.profile:
            label, results = "profile", profile(binary, output, driver, args.modes)
        else:
            label, results = "correctness", correctness(binary, output, driver, args.modes, args.vertex_stress)
        summary = {"binary": str(binary), "sha256": digest, "driver": driver, "results": results}
        summary["cargo_triangles_per_mesh"] = 3072 if args.vertex_stress else 12
        if args.timing or args.split_timing:
            summary["protocol"] = {
                "resolution": [960, 540],
                "warmup_frames": 60,
                "measured_frames": 120,
                "metrics": FIELDS,
                "ordering": "alternating baseline/test and test/baseline per process pair",
                "paired_delta": ("split-only" if args.split_timing else "HZB") + " minus same-route frustum",
                "independent_pairs": args.repeats,
                "aggregate": "median of within-pair percentile differences",
            }
        elif args.profile:
            summary["protocol"] = {
                "resolution": [960, 540],
                "statistic": "median milliseconds between named RD timestamp and following timestamp",
            }
        else:
            comparison = (
                "same-driver HZB/frustum RGB pixels"
                if args.vertex_stress
                else "same-driver route baseline RGB pixels and visible-fragment FRAGCOORD.z witness"
            )
            summary["protocol"] = {
                "stages": ["closed"] if args.vertex_stress else list(EXPECTED),
                "modes": args.modes,
                "comparisons": comparison,
            }
        (output / f"{driver}-{label}-summary.json").write_text(json.dumps(summary, indent=2), encoding="utf8")


if __name__ == "__main__":
    main()
