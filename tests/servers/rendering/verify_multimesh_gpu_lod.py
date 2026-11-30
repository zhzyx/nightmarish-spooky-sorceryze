"""Compare actual MultiMesh indirect draws with separately rendered MeshInstance3Ds."""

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

from PIL import Image, ImageChops

STAGES = ("initial", "moved", "prefix", "edited", "ortho", "disabled", "shadow_off", "shadow_on")


def launch(binary, output, driver, route, prepass, layout="", repeat=0, audit=False, coexistence=False):
    label = f"{driver}-{route}-{'prepass' if prepass else 'color'}"
    if layout:
        label += f"-{layout}-{repeat}"
    if audit:
        label += "-audit"
    prefix = output / label
    with tempfile.TemporaryDirectory(prefix="multimesh-lod-", ignore_cleanup_errors=True) as tmp:
        project = Path(tmp)
        scene_enabled = str(coexistence and route == "gpu").lower()
        (project / "project.godot").write_text(
            f"""config_version=5
[application]
config/name="MultiMesh LOD verification"
[display]
window/size/viewport_width=640
window/size/viewport_height=360
window/vsync/vsync_mode=0
[rendering]
renderer/rendering_method="forward_plus"
renderer/forward_plus/multimesh_gpu_lod={str(route == "gpu").lower()}
renderer/forward_plus/gpu_scene_batching={scene_enabled}
renderer/forward_plus/gpu_scene_culling={scene_enabled}
renderer/forward_plus/gpu_scene_resident_culling={scene_enabled}
renderer/forward_plus/gpu_scene_hzb={scene_enabled}
driver/depth_prepass/enable={str(prepass).lower()}
""",
            encoding="utf8",
        )
        shutil.copyfile(Path(__file__).with_suffix(".gd"), project / "check.gd")
        env = dict(
            os.environ,
            GODOT_GPU_SCENE_VERIFY="1" if audit or not layout else "",
            LOD_AUDIT="1" if audit else "",
            LOD_BENCHMARK=layout,
            LOD_OUTPUT=str(prefix),
            LOD_ROUTE=route,
            LOD_COEXISTENCE="1" if coexistence else "",
        )
        args = [
            str(binary),
            "--path",
            tmp,
            "--rendering-method",
            "forward_plus",
            "--rendering-driver",
            driver,
            "--script",
            "res://check.gd",
        ]
        with prefix.with_suffix(".log").open("wb") as stream:
            subprocess.run(args, env=env, stdout=stream, stderr=subprocess.STDOUT, timeout=120, check=True)
    log = prefix.with_suffix(".log").read_text(encoding="utf8", errors="replace")
    if f"MULTIMESH_LOD_TEST {driver}" not in log or re.search(r"(?im)^(?:(?:USER|SHADER|SCRIPT) )?ERROR:", log):
        raise RuntimeError(f"Rendering failed, see {prefix}.log")
    bins = [[int(v) for v in s.split(",")] for s in re.findall(r"MultiMesh GPU LOD counts=([0-9,]+)", log)]
    if route == "gpu" and not layout:
        if not any(len(row) == 6 and all(n > 0 for n in row) and sum(row) == 270 for row in bins):
            raise AssertionError(f"Six populated indirect commands expected, got {bins[:2]}")
        if not any(sum(row) == 134 for row in bins):
            raise AssertionError("Missing visible_instance_count=67 in indirect arguments")
        if coexistence and not re.search(
            r"GPUScene verify: runs=\d+ batches=[1-9]\d* candidates=[1-9]\d* visible=[1-9]\d*", log
        ):
            raise AssertionError("Missing ordinary GPUScene draw in the mixed scene")
        if (
            coexistence
            and prepass
            and not re.search(r"GPUScene HZB: token=\d+ route=A phase=draw visible=16 prefix=0 active=1", log)
        ):
            raise AssertionError("Missing active HZB pass alongside the MultiMesh")
    elif bins and not audit:
        raise AssertionError("Unexpected GPU path")
    return prefix, bins


def compare(before, after):
    with Image.open(before) as left, Image.open(after) as right:
        diff = ImageChops.difference(left.convert("RGB"), right.convert("RGB"))
        return sum(bool(r | g | b) for r, g, b in zip(*[band.tobytes() for band in diff.split()]))


def benchmark(binary, output, drivers, repeats):
    summary = {}
    for driver in drivers:
        for layout in ("near", "mixed"):
            pairs = []
            for repeat in range(repeats):
                pair = {}
                order = ("legacy", "gpu") if repeat % 2 == 0 else ("gpu", "legacy")
                for route in order:
                    prefix, _ = launch(binary, output, driver, route, False, layout, repeat)
                    samples = json.loads(prefix.with_suffix(".json").read_text())
                    if len(samples) != 160 or any(not (0 < v < float("inf")) for row in samples for v in row):
                        raise ValueError(f"Invalid timing data in {prefix}")
                    pair[route] = {
                        name: statistics.quantiles(values, n=100, method="inclusive")[94]
                        for name, values in zip(("cpu", "gpu", "frame"), zip(*samples))
                    }
                pairs.append(pair)
            delta = {
                name: statistics.median(p["gpu"][name] - p["legacy"][name] for p in pairs)
                for name in ("cpu", "gpu", "frame")
            }
            summary[f"{driver}-{layout}"] = dict(p95_ms=pairs, median_paired_delta_ms=delta)
            print(driver, layout, delta, flush=True)
    return summary


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--drivers", nargs="+", default=["vulkan", "d3d12"])
    actions = parser.add_mutually_exclusive_group()
    actions.add_argument("--timing", action="store_true")
    actions.add_argument("--audit", action="store_true")
    actions.add_argument(
        "--coexistence", action="store_true", help="Also render ordinary GPUScene meshes alongside the MultiMesh"
    )
    parser.add_argument("--repeats", type=int, default=3)
    args = parser.parse_args()
    binary, output = args.binary.resolve(), args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    with binary.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    if args.audit:
        results = {}
        for driver in args.drivers:
            for layout in ("near", "mixed"):
                _, bins = launch(binary, output, driver, "gpu", False, layout, audit=True)
                if not bins or any(len(v) != 3 or sum(v) != 4096 for v in bins):
                    raise AssertionError("Invalid audit counts")
                expected = [4096, 0, 0] if layout == "near" else [1024, 1024, 2048]
                if any(row != expected for row in bins):
                    raise AssertionError(f"Fixture did not exercise the expected LODs: {bins[-1]}")
                results[f"{driver}-{layout}"] = bins[-1]
        (output / "audit.json").write_text(
            json.dumps(dict(candidate_sha256=digest, counts=results), indent=2), encoding="utf8"
        )
        return
    if args.timing:
        results = benchmark(binary, output, args.drivers, args.repeats)
        (output / "timing.json").write_text(
            json.dumps(dict(candidate_sha256=digest, results=results), indent=2), encoding="utf8"
        )
        return
    results = {}
    for driver in args.drivers:
        for prepass in (False, True):
            legacy, _ = launch(binary, output, driver, "legacy", prepass, coexistence=args.coexistence)
            reference, _ = launch(binary, output, driver, "reference", prepass, coexistence=args.coexistence)
            candidate, bins = launch(binary, output, driver, "gpu", prepass, coexistence=args.coexistence)
            differences = {s: compare(f"{reference}.{s}.png", f"{candidate}.{s}.png") for s in STAGES}
            sensitivity = compare(f"{legacy}.initial.png", f"{reference}.initial.png")
            print(driver, prepass, differences, sensitivity, bins[:1], flush=True)
            shadow_pixels = compare(f"{reference}.shadow_off.png", f"{reference}.shadow_on.png")
            if any(differences.values()) or not sensitivity or not shadow_pixels:
                raise AssertionError("Image regression or insensitive fixture")
            results[f"{driver}-prepass-{prepass}"] = dict(
                differing_pixels=differences,
                legacy_initial_differing_pixels=sensitivity,
                shadow_witness_pixels=shadow_pixels,
                indirect_counts=bins[0],
            )
    (output / "summary.json").write_text(
        json.dumps(dict(candidate_sha256=digest, results=results), indent=2), encoding="utf8"
    )


if __name__ == "__main__":
    main()
