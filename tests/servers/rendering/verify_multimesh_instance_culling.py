"""Run Forward+ MultiMesh instance culling on real GPU drivers, compare pixels and submitted counts."""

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

CASES = {
    "frustum": 90,
    "nonindexed": 90,
    "ortho": 90,
    "prefix": 34,
    "distance": 3,
    "empty": 0,
    "group-lod": 8,
    "hzb-mixed": 3,
    "ignore-all": 2,
    "hzb-motion": 3,
    "hzb-views": 3,
    "hzb": 3,
    "hzb-no-prepass": 4,
    "hzb-ignore": 4,
}
COUNTS = re.compile(r"MultiMesh culling phase=(base|hzb) counts=([0-9,]+)")
ERROR = re.compile(r"(?im)^\s*(?:(?:USER|SHADER|SCRIPT) )?ERROR:")


def pixels(a, b):
    with Image.open(a) as left, Image.open(b) as right:
        diff = ImageChops.difference(left.convert("RGB"), right.convert("RGB"))
        return sum(bool(r | g | b) for r, g, b in zip(*(band.tobytes() for band in diff.split())))


def launch(binary, output, driver, case, route, *, lod=False, hzb=False, prepass=True, repeat=None, audit=False):
    timing = repeat is not None
    cull = route == "cull"
    limit = 10 if case in ("distance", "empty", "ignore-all") else 0
    label = f"{driver}-{case}-{route}-lod{int(lod)}-hzb{int(hzb)}"
    if audit:
        label += "-audit"
    if timing:
        label += f"-r{repeat}"
    prefix = output / label

    def truth(b):
        return str(bool(b)).lower()

    with tempfile.TemporaryDirectory(prefix="mm-instance-cull-", ignore_cleanup_errors=True) as tmp:
        project = Path(tmp)
        (project / "project.godot").write_text(
            f"""config_version=5
[application]
config/name="Explicit MultiMesh culling verification"
[display]
window/size/viewport_width=640
window/size/viewport_height=360
window/vsync/vsync_mode=0
[rendering]
renderer/rendering_method="forward_plus"
renderer/forward_plus/multimesh_gpu_culling={truth(cull)}
renderer/forward_plus/multimesh_gpu_lod={truth(lod)}
renderer/forward_plus/multimesh_instance_cull_distance={limit}.0
renderer/forward_plus/gpu_scene_batching={truth(case == "hzb-mixed" and cull)}
renderer/forward_plus/gpu_scene_culling={truth(case == "hzb-mixed" and cull)}
renderer/forward_plus/gpu_scene_resident_culling=false
renderer/forward_plus/gpu_scene_hzb={truth(hzb)}
driver/depth_prepass/enable={truth(prepass)}
""",
            encoding="utf8",
        )
        legacy = case == "lod-shadow"
        script = (
            Path(__file__).with_name("verify_multimesh_gpu_lod.gd") if legacy else Path(__file__).with_suffix(".gd")
        )
        shutil.copyfile(script, project / "verify.gd")
        env = dict(
            os.environ,
            MM_CASE=case,
            MM_ROUTE=route,
            MM_OUTPUT=str(prefix),
            MM_AUDIT="1" if audit else "",
            LOD_ROUTE="reference" if route == "reference" else "gpu",
            LOD_OUTPUT=str(prefix),
            LOD_BENCHMARK="",
            LOD_AUDIT="",
            LOD_COEXISTENCE="",
            GODOT_GPU_SCENE_VERIFY="0" if timing else "1",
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
            "res://verify.gd",
        ]
        with prefix.with_suffix(".log").open("wb") as stream:
            subprocess.run(args, env=env, stdout=stream, stderr=subprocess.STDOUT, timeout=120, check=True)
    log = prefix.with_suffix(".log").read_text(encoding="utf8", errors="replace")
    marker = "MULTIMESH_LOD_TEST " if legacy else "MM_DONE "
    if marker + driver not in log or ERROR.search(log):
        raise RuntimeError(f"Render failed: {prefix}.log")
    if case == "hzb-mixed" and cull and not re.search(r"GPUScene HZB:.*phase=draw.*active=1", log):
        raise AssertionError(f"Ordinary GPUScene HZB was inactive, see {prefix}.log")
    if not legacy:
        settings = re.search(r"MM_SETTINGS (\w+) (\w+) (\w+) ([\d.]+)", log)
        if (
            not settings
            or settings.groups()[:3] != (truth(cull), truth(lod), truth(hzb))
            or float(settings[4]) != limit
        ):
            raise AssertionError(f"Settings mismatch: {prefix}.log")
    counts = {
        phase: sorted({tuple(map(int, nums.split(","))) for p, nums in COUNTS.findall(log) if p == phase})
        for phase in ("base", "hzb")
    }
    if (not cull or timing) and any(counts.values()):
        raise AssertionError(f"Unexpected readback: {prefix}.log")
    return prefix, counts


def functional(binary, output, driver, cases):
    results = {}
    for case in cases:
        if case == "lod-shadow":
            baseline, _ = launch(binary, output, driver, case, "reference")
            old, _ = launch(binary, output, driver, case, "off", lod=True)
            new, counts = launch(binary, output, driver, case, "cull", lod=True)
            diffs = {}
            for stage in ("initial", "moved", "prefix", "edited", "ortho", "disabled", "shadow_off", "shadow_on"):
                ref = f"{baseline}.{stage}.png"
                diffs[stage] = [pixels(ref, f"{p}.{stage}.png") for p in (old, new)]
            shadow_changed = pixels(f"{new}.shadow_off.png", f"{new}.shadow_on.png")
            if any(any(pair) for pair in diffs.values()) or not shadow_changed:
                raise AssertionError(f"LOD or shadow regression, {diffs} shadow witness={shadow_changed}")
            results[case] = dict(differing_pixels=diffs, shadow_witness=shadow_changed, counts=counts)
            continue
        prepass = case != "hzb-no-prepass"
        ref, _ = launch(binary, output, driver, case, "reference", prepass=prepass)
        old, _ = launch(binary, output, driver, case, "off", prepass=prepass)
        hzb = case.startswith("hzb")
        new, counts = launch(binary, output, driver, case, "cull", hzb=hzb, prepass=prepass)
        actual = pixels(ref.with_suffix(".png"), new.with_suffix(".png"))
        old_diff = pixels(ref.with_suffix(".png"), old.with_suffix(".png"))
        phase = "hzb" if case in ("hzb", "hzb-motion", "hzb-views", "hzb-mixed") else "base"
        expected_count = (CASES[case],)
        # A disabled occlusion flag may commit an equivalent base-only refinement.
        submitted = counts[phase] or (counts["hzb"] if case == "hzb-ignore" else [])
        expected_rows = [expected_count]
        if case in ("hzb-motion", "hzb-views"):
            expected_rows = [(3,), (4,)]
        if case == "ignore-all" and not submitted:
            expected_rows = []  # Ordinary path preserves both original instances.
        if actual or submitted != expected_rows or (case in ("distance", "empty")) != bool(old_diff):
            raise AssertionError(
                f"{case} expected {expected_count}; counts={counts}; new/ref={actual}; off/ref={old_diff}"
            )
        witness = {}
        if case == "group-lod":
            full, _ = launch(binary, output, driver, case, "full")
            witness["level_zero_vs_fixed_level_pixels"] = pixels(full.with_suffix(".png"), ref.with_suffix(".png"))
            if not witness["level_zero_vs_fixed_level_pixels"]:
                raise AssertionError("Reference did not distinguish fixed nonzero group level from level 0")
        if case in ("hzb-motion", "hzb-views"):
            stages = ["open", "closed"] if case == "hzb-motion" else ["second"]
            for stage in stages:
                witness[stage + "_vs_reference_pixels"] = pixels(f"{new}.{stage}.png", f"{ref}.{stage}.png")
                if witness[stage + "_vs_reference_pixels"]:
                    raise AssertionError(f"Wrong current depth or view in {case} {stage}")
            if case == "hzb-motion":
                witness["reference_revealed_pixels"] = pixels(f"{ref}.open.png", ref.with_suffix(".png"))
                if not witness["reference_revealed_pixels"] or pixels(f"{ref}.closed.png", ref.with_suffix(".png")):
                    raise AssertionError("Moving occluder did not reveal and cover reference again")
        if case == "hzb":
            plain, plain_counts = launch(binary, output, driver, case, "cull", hzb=False)
            witness["hzb_off_counts"] = plain_counts["base"]
            if plain_counts["base"] != [(4,)] or pixels(new.with_suffix(".png"), plain.with_suffix(".png")):
                raise AssertionError("Expected an isolated occlusion reject with identical pixels")
        if case == "hzb-no-prepass" and counts["hzb"]:
            raise AssertionError("HZB committed without current prepass")
        if case == "hzb-ignore" and any(c != (4,) for c in counts["hzb"]):
            raise AssertionError("Ignore-occlusion geometry was culled")
        results[case] = dict(
            counts=counts, new_vs_reference_pixels=actual, off_vs_reference_pixels=old_diff, witness=witness
        )
        print(driver, case, results[case], flush=True)
    return results


def benchmark(binary, output, driver, repeats):
    results = {}
    for case in ("bench-visible", "bench-frustum", "bench-occluded"):
        pairs = []
        occlusion = case == "bench-occluded"
        _, audit_counts = launch(binary, output, driver, case, "cull", hzb=occlusion, audit=True)
        expected = {"bench-visible": 2048, "bench-frustum": 256, "bench-occluded": 1}[case]
        if audit_counts["hzb" if occlusion else "base"] != [(expected,)]:
            raise AssertionError(f"Benchmark did not exercise expected workload: {audit_counts}")
        baseline_counts = None
        if occlusion:
            _, baseline_counts = launch(binary, output, driver, case, "cull", hzb=False, audit=True)
            if baseline_counts["base"] != [(2049,)]:
                raise AssertionError(f"Unexpected pre-HZB count: {baseline_counts}")
        for r in range(repeats):
            pair = {}
            for enabled in (False, True) if r % 2 == 0 else (True, False):
                prefix, _ = launch(
                    binary,
                    output,
                    driver,
                    case,
                    "cull" if occlusion or enabled else "off",
                    hzb=occlusion and enabled,
                    repeat=r,
                )
                samples = json.loads(prefix.with_suffix(".json").read_text())
                if len(samples) != 72 or any(not 0 < t < float("inf") for row in samples for t in row):
                    raise ValueError(f"Invalid timing: {prefix}")
                pair[str(enabled)] = {
                    metric: statistics.quantiles(values, n=100, method="inclusive")[94]
                    for metric, values in zip(("cpu", "gpu", "frame"), zip(*samples))
                }
            pairs.append(pair)
        results[case] = dict(
            audit_counts=audit_counts,
            hzb_off_audit_counts=baseline_counts,
            sources=2049 if occlusion else 2048,
            p95_ms=pairs,
            paired_median_delta_ms={
                k: statistics.median(p["True"][k] - p["False"][k] for p in pairs) for k in ("cpu", "gpu", "frame")
            },
        )
        print(driver, case, results[case], flush=True)
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--drivers", nargs="+", default=["vulkan", "d3d12"])
    parser.add_argument("--cases", nargs="+", choices=[*CASES, "lod-shadow"], default=[*CASES, "lod-shadow"])
    parser.add_argument("--timing", action="store_true")
    parser.add_argument("--repeats", type=int, default=3)
    args = parser.parse_args()
    binary, output = args.binary.resolve(), args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    with binary.open("rb") as stream:
        hasher = hashlib.sha256()
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            hasher.update(chunk)
        digest = hasher.hexdigest()
    for driver in args.drivers:
        results = (
            benchmark(binary, output, driver, args.repeats)
            if args.timing
            else functional(binary, output, driver, args.cases)
        )
        mode = "timing" if args.timing else "verification"
        (output / f"{driver}-{mode}.json").write_text(
            json.dumps(dict(binary=str(binary), sha256=digest, results=results), indent=2), encoding="utf8"
        )


if __name__ == "__main__":
    main()
