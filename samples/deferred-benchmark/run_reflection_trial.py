"""Desktop Deferred reflection-probe fixture, capture analysis and matched 1080p timing."""

import argparse
import array
import json
import math
import os
import shutil
import statistics
import subprocess
import sys
from pathlib import Path

from run_ssao_trial import HERE, STAGES, percentile, read, sha

CAPTURES = (
    "off",
    "first_capture",
    "published",
    "published_repeat",
    "overlap",
    "box_only",
    "box_ambient",
    "environment_ambient",
    "update_first",
    "updated",
    "removed",
    "reuse_first",
    "reused",
)
TRANSITIONS = {"first_capture", "update_first", "reuse_first"}
ABS_FLOOR = 0.002
REL_LIMIT = 0.02
IOU_LIMIT = 0.95
TIMING_ORDER = (
    ("F-off", "D-off", "F-static", "D-static", "F-update", "D-update"),
    ("D-update", "F-update", "D-static", "F-static", "D-off", "F-off"),
    ("D-static", "F-static", "D-update", "F-update", "D-off", "F-off"),
    ("F-off", "D-off", "F-update", "D-update", "F-static", "D-static"),
)
SSR_TIMING_ORDER = (
    ("F-off", "D-off", "D-on", "F-on"),
    ("D-off", "F-on", "F-off", "D-on"),
    ("F-on", "D-on", "D-off", "F-off"),
    ("D-on", "F-off", "F-on", "D-off"),
)
TIMING_FIELDS = (
    "frame_gpu_ms",
    "viewport_gpu_ms",
    "viewport_cpu_ms",
    "wall_ms",
    "draw_submit_ms",
    "ssr_gpu_ms",
    "forward_opaque_gpu_ms",
    "gbuffer_gpu_ms",
    "deferred_light_gpu_ms",
)


def run(args, driver, root, mode, *, reverse=False, lights=1, probe="off", half=False, atlas_size=256):
    project = root / "project"
    project.mkdir(parents=True, exist_ok=False)
    for name in ("reflection_fixture.gd", "reflection_fixture.tscn", "ssao_fixture.gd"):
        shutil.copyfile(HERE / name, project / name)
    config = (HERE / "project.godot").read_text(encoding="utf-8")
    config = config.replace("benchmark.tscn", "reflection_fixture.tscn")
    config = config.replace("opaque_shading=0", f"opaque_shading={int(mode == 'deferred')}")
    capacity = 1 if args.probe_eviction else 2
    config += f"\nreflections/reflection_atlas/reflection_count={capacity}\n"
    if args.probe_resize:
        config += f"reflections/reflection_atlas/reflection_size={atlas_size}\n"
    config += f"environment/screen_space_reflection/half_size={str(half).lower()}\n"
    # Two viewports can each enqueue six opaque capture faces in one frame.
    config += "\n[debug]\nsettings/profiler/max_timestamp_query_elements=1024\n"
    (project / "project.godot").write_text(config, encoding="utf-8")
    env = dict(
        os.environ,
        REFLECTION_OUTPUT=str(root),
        REFLECTION_REVERSE=str(int(reverse)),
        REFLECTION_PHASE=args.phase,
        REFLECTION_FRAMES=str(args.frames),
        REFLECTION_WARMUP=str(args.warmup),
        REFLECTION_LIGHTS=str(lights),
        REFLECTION_PROBE=probe,
        REFLECTION_EFFECT=args.effect,
        REFLECTION_SSR_HALF=str(int(half)),
        REFLECTION_SSR_LIFECYCLE=str(int(args.ssr_lifecycle)),
        REFLECTION_PROBE_EVICTION=str(int(args.probe_eviction)),
        REFLECTION_PROBE_RESIZE=str(int(args.probe_resize)),
        REFLECTION_SSR_TIMING_PROBE=str(int(args.ssr_timing_probe)),
    )
    invocation = [
        str(args.exe),
        "--path",
        str(project),
        "--rendering-method",
        "forward_plus",
        "--rendering-driver",
        driver,
        "--audio-driver",
        "Dummy",
        "--verbose",
        "--disable-render-loop",
        "--gpu-profile",
        "--max-fps",
        "0",
        "--log-file",
        str(root / "engine.log"),
    ]
    (root / "invocation.json").write_text(
        json.dumps(
            {
                "command": invocation,
                "fixture_environment": {k: v for k, v in env.items() if k.startswith("REFLECTION_")},
            },
            indent=2,
        ),
        encoding="utf-8",
    )
    with (root / "process.log").open("wb") as stream:
        completed = subprocess.run(
            invocation,
            env=env,
            stdout=stream,
            stderr=subprocess.STDOUT,
            timeout=420,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
    if completed.returncode or not (root / "manifest.json").is_file():
        raise RuntimeError(f"Engine run failed: {root}")
    result = manifest(root, driver, mode)
    try:
        shutil.rmtree(project)
    except PermissionError as error:
        if os.name != "nt" or getattr(error, "winerror", None) not in (5, 32):
            raise
        (root / "cleanup.json").write_text(
            json.dumps({"retained_project": str(project), "winerror": error.winerror}), encoding="utf-8"
        )
    return result


def manifest(case, driver, mode):
    result = json.loads((case / "manifest.json").read_text(encoding="utf-8"))
    if result["failure"] or result["driver"] != driver or result["opaque_shading"] != int(mode == "deferred"):
        raise ValueError(f"Invalid fixture/driver/mode: {case}: {result['failure']}")
    return result


def renderer_errors(case, driver):
    lines = (case / "engine.log").read_text(encoding="utf-8", errors="replace").splitlines()
    errors = []
    for index, line in enumerate(lines):
        if not line.lstrip().startswith(("ERROR:", "SCRIPT ERROR:")):
            continue
        detail = lines[index + 1].strip() if index + 1 < len(lines) else ""
        if (
            driver == "vulkan"
            and "Loader Message" in line
            and detail.startswith("loader_get_json: Failed to open JSON file ")
            and detail.endswith(("EOSOverlayVkLayer-Win32.json", "EOSOverlayVkLayer-Win64.json"))
        ):
            continue
        errors.append(f"{line} {detail}")
    return errors


def route(markers):
    deferred = all(stage in markers for stage in STAGES)
    forward = all(stage in markers for stage in ("Forward Opaque", "Forward Opaque End"))
    if deferred == forward:
        return "unobserved"
    sequence = STAGES if deferred else ("Forward Opaque", "Forward Opaque End")
    if sorted(sequence, key=markers.index) != list(sequence):
        return "unobserved"
    return "deferred" if deferred else "forward"


def regions(width, height):
    for y in range(height):
        for x in range(width):
            wx = (x + 0.5 - width / 2) * 5 / height
            wy = (height / 2 - y - 0.5) * 5 / height
            name = ""
            if -0.55 <= wy <= 0.3:
                for index, material in enumerate(("gloss", "mid", "rough", "diffuse", "prelit", "masked")):
                    if abs(wx - (-2.75 + index * 1.1)) < 0.30:
                        name = material
                        break
            if 0.95 < wy < 1.13 and abs(wx) < 2.1:
                name = "glass"
            if name:
                yield (y * width + x) * 12, name


def compare(images, size, threshold):
    groups = {}
    f0, f1, d0, d1 = images
    for index, name in regions(*size):
        first = [f1[i] - f0[i] for i in range(index, index + 3)]
        second = [d1[i] - d0[i] for i in range(index, index + 3)]
        a, b = max(map(abs, first)), max(map(abs, second))
        residual = max(abs(x - y) for x, y in zip(first, second))
        group = groups.setdefault(
            name,
            {
                "forward_pixels": 0,
                "deferred_pixels": 0,
                "union": 0,
                "intersection": 0,
                "relative": [],
                "quiet": [],
                "all": [],
                "forward_rgb_delta": [0.0] * 3,
                "pixels": 0,
            },
        )
        group["pixels"] += 1
        for channel, value in enumerate(first):
            group["forward_rgb_delta"][channel] += value
        group["forward_pixels"] += a > threshold
        group["deferred_pixels"] += b > threshold
        group["union"] += max(a, b) > threshold
        group["intersection"] += min(a, b) > threshold
        group["all"].append(residual)
        if a > threshold:
            group["relative"].append(residual / a)
        else:
            group["quiet"].append(residual)
    for group in groups.values():
        group["mean_forward_rgb_delta"] = [x / group["pixels"] for x in group.pop("forward_rgb_delta")]
        group["iou"] = group["intersection"] / group["union"] if group["union"] else None
        group["relative_p95"] = percentile(group.pop("relative"))
        group["quiet_abs_p95"] = percentile(group.pop("quiet"))
        group["abs_p95"] = percentile(group.pop("all"))
        if not group["forward_pixels"]:
            group["parity"] = not group["deferred_pixels"]
        else:
            group["parity"] = group["iou"] >= IOU_LIMIT and (
                group["relative_p95"] <= REL_LIMIT or group["abs_p95"] <= threshold
            )
    return groups


def capture_analysis(output, driver):
    cases = {mode: output / driver / mode for mode in ("forward", "deferred", "deferred_reverse")}
    rec = {mode: manifest(path, driver, mode.split("_")[0])["records"] for mode, path in cases.items()}
    report = {"routes": {}, "effects": {}, "captures": {}, "failures": []}
    for mode, records in rec.items():
        report["failures"].extend(renderer_errors(cases[mode], driver))
        for stage in CAPTURES:
            for view in "AB":
                key = f"{stage}_{view}"
                record = records[key]
                actual = route(record["markers"])
                report["routes"][f"{mode}/{key}"] = actual
                expected = mode.split("_")[0]
                if (
                    record["size"] != [192, 120]
                    or actual == "unobserved"
                    or (actual != expected and stage not in TRANSITIONS)
                ):
                    report["failures"].append(f"route or size: {mode}/{key}")
                faces = record.get("reflection_faces", [])
                if faces:
                    report["captures"][f"{mode}/{key}"] = faces
                    if any(route(face["opaque"]) == "deferred" for face in faces):
                        report["failures"].append(f"reflection capture used Deferred: {mode}/{key}")
        if not any(
            key.startswith(f"{mode}/") and any(route(face["opaque"]) == "forward" for face in faces)
            for key, faces in report["captures"].items()
        ):
            report["failures"].append(f"missing Forward+ capture-face evidence: {mode}")
    for mode in ("deferred", "deferred_reverse"):
        for view in "AB":

            def load(label, run):
                key = f"{label}_{view}"
                return read(cases[run], key, rec[run])

            fresh = {run: load("published", run) for run in ("forward", mode)}
            repeats = {run: load("published_repeat", run) for run in ("forward", mode)}
            noise = percentile(
                [
                    abs(values[i + k] - repeats[run][i + k])
                    for run, values in fresh.items()
                    for i in range(0, len(values), 12)
                    for k in range(3)
                ],
                0.999,
            )
            threshold = max(ABS_FLOOR, 4 * noise)
            baselines = {
                "first_capture": "off",
                "published": "off",
                "overlap": "published",
                "box_only": "overlap",
                "box_ambient": "box_only",
                "environment_ambient": "box_ambient",
                "update_first": "environment_ambient",
                "updated": "environment_ambient",
                "removed": "updated",
                "reuse_first": "removed",
                "reused": "removed",
            }
            expected_signals = {
                "published": ("gloss", "mid", "rough", "prelit"),
                "overlap": ("mid", "rough", "prelit"),
                "box_only": ("gloss", "mid", "prelit"),
                "box_ambient": ("diffuse", "glass"),
                "environment_ambient": ("diffuse", "glass"),
            }
            if view == "B":
                for stage in ("updated", "removed", "reused"):
                    expected_signals[stage] = ("gloss", "mid", "rough", "prelit")
            for stage, baseline in baselines.items():
                images = [load(label, run) for run in ("forward", mode) for label in (baseline, stage)]
                groups = compare(images, [192, 120], threshold)
                report["effects"][f"{mode}/{stage}/{view}"] = {
                    "aa_p999": noise,
                    "threshold": threshold,
                    "regions": groups,
                }
                if any(not group["parity"] for group in groups.values()):
                    report["failures"].append(f"effect parity: {mode}/{stage}/{view}")
                empty = [region for region in expected_signals.get(stage, ()) if groups[region]["forward_pixels"] < 25]
                if empty:
                    report["failures"].append(f"empty reference ROI: {mode}/{stage}/{view}/{','.join(empty)}")
                if groups["masked"]["union"] != 0:
                    report["failures"].append(f"receiver mask leaked: {mode}/{stage}/{view}")
                if stage == "published":
                    gloss = groups["gloss"]
                    dominant = max(range(3), key=gloss["mean_forward_rgb_delta"].__getitem__)
                    if dominant != (0 if view == "A" else 2):
                        report["failures"].append(f"incorrect source color: {mode}/{stage}/{view}")
                if (
                    view == "A"
                    and stage in {"update_first", "updated", "removed", "reuse_first", "reused"}
                    and any(group["union"] for group in groups.values())
                ):
                    report["failures"].append(f"other viewport changed: {mode}/{stage}/{view}")
    return report


SSR_STAGES = (
    "ssr_off",
    "ssr_first",
    "ssr_only",
    "ssr_only_repeat",
    "ssr_and_probe",
    "probe_only",
    "ssr_moved_B",
    "ssr_moved_B_off",
    "ssr_moved_B_no_probe",
)
SSR_LIFECYCLE = ("odd_first", "odd_warm", "cut_first", "cut_warm", "transparent_off", "transparent_restored")
SSR_TINY = ("half_axis_one", "half_recover_first", "half_recovered")

EVICTION_STAGES = {
    "home_off": (0, None),
    "red_published": (0, 0),
    "remote_off": (20, None),
    "blue_first": (20, None),
    "blue_published": (20, 2),
    "red_retry_first": (0, None),
    "red_recovered": (0, 0),
    "blue_retry_first": (20, None),
    "blue_recovered": (20, 2),
}
EVICTION_COLD = {"blue_first", "red_retry_first", "blue_retry_first"}


def eviction_analysis(output, driver):
    report = {"routes": {}, "effects": {}, "ownership": {}, "failures": []}
    cases = {mode: output / mode for mode in ("forward", "deferred")}
    records = {}
    for mode, case in cases.items():
        raw = manifest(case, driver, mode)
        report["failures"].extend(renderer_errors(case, driver))
        if raw.get("reflection_capacity") != 1:
            report["failures"].append(f"atlas is not one slot: {mode}")
        records[mode] = raw["records"]
        red = records[mode]["red_published_A"]["live_probes"].get("first")
        blue = records[mode]["blue_published_A"]["live_probes"].get("second")
        if not red or not blue or blue == red:
            report["failures"].append(f"missing distinct probe node IDs: {mode}")
        for stage, (offset, _) in EVICTION_STAGES.items():
            key = f"{stage}_A"
            item = records[mode][key]
            actual = route(item["markers"])
            report["routes"][f"{mode}/{stage}"] = actual
            if (
                actual == "unobserved"
                or item["size"] != [192, 120]
                or item["camera_x"] != offset
                or stage not in EVICTION_COLD
                and actual != mode
            ):
                report["failures"].append(f"route/camera: {mode}/{stage}")
            alive = item["live_probes"]
            faces = item.get("reflection_faces", [])
            followup = item.get("capture_followup", [])
            report["ownership"][f"{mode}/{stage}"] = {
                "camera_x": offset,
                "live_probes": alive,
                "capture_faces": faces,
                "capture_followup": followup,
            }
            expected_alive = (
                {}
                if stage == "home_off"
                else {"first": red}
                if stage in {"red_published", "remote_off"}
                else {"first": red, "second": blue}
            )
            if alive != expected_alive:
                report["failures"].append(f"probe instance lifetime changed: {mode}/{stage}")
            if stage in EVICTION_COLD:
                submissions = [faces] + [sample["faces"] for sample in followup]
                complete = any(
                    {face["face"] for face in submission if route(face["opaque"]) == "forward"} == set(range(6))
                    for submission in submissions
                )
                if not complete:
                    report["failures"].append(f"missing six Forward+ faces for new claim/retry: {mode}/{stage}")
    for stage, (offset, dominant) in EVICTION_STAGES.items():
        if stage in {"home_off", "remote_off"}:
            continue
        base = "home_off" if offset == 0 else "remote_off"
        captures = [read(cases[mode], f"{label}_A", records[mode]) for mode in cases for label in (base, stage)]
        groups = compare(captures, [192, 120], ABS_FLOOR)
        report["effects"][stage] = groups
        if any(not group["parity"] for group in groups.values()) or groups["masked"]["union"]:
            report["failures"].append(f"render parity/mask: {stage}")
        if dominant is None:
            if any(group["union"] for group in groups.values()):
                report["failures"].append(f"old atlas color leaked while capturing: {stage}")
        else:
            for cohort in ("gloss", "mid", "rough", "prelit"):
                group = groups[cohort]
                rgb = group["mean_forward_rgb_delta"]
                if group["forward_pixels"] < 25 or rgb[dominant] < 3 * max(rgb[i] for i in range(3) if i != dominant):
                    report["failures"].append(f"fresh slot color missing or contaminated: {stage}/{cohort}")
    return report


RESIZE_STAGES = (
    "before_probe",
    "static_probe",
    "emissive_always",
    "always_light_on",
    "always_light_off",
    "always_light_restored",
)


def resize_regions(width, height):
    for y in range(height):
        for x in range(width):
            region = "all"
            if x > width * 0.64 and y < height * 0.35:
                region = "top_right"
            elif x < width * 0.36 and y > height * 0.65:
                region = "bottom_left"
            yield (y * width + x) * 12, region


def resize_delta(off, on, reference=None):
    regions = {
        name: {"residual": [], "relative": [], "response": [], "overlap": 0, "union": 0}
        for name in ("all", "top_right", "bottom_left")
    }
    for index, name in resize_regions(192, 120):
        delta = [on[index + c] - off[index + c] for c in range(3)]
        magnitude = max(map(abs, delta))
        if reference is not None:
            ref_delta = [reference[1][index + c] - reference[0][index + c] for c in range(3)]
            ref_mag = max(map(abs, ref_delta))
            residual = max(abs(a - b) for a, b in zip(delta, ref_delta))
        for region in ("all", name) if name != "all" else ("all",):
            group = regions[region]
            group["response"].append(magnitude)
            if reference is not None:
                group["union"] += max(magnitude, ref_mag) > ABS_FLOOR
                group["overlap"] += min(magnitude, ref_mag) > ABS_FLOOR
                if ref_mag > ABS_FLOOR:
                    group["residual"].append(residual)
                    group["relative"].append(residual / ref_mag)
    for group in regions.values():
        output = group.pop("response")
        group["affected_pixels"] = sum(x > ABS_FLOOR for x in output)
        group["peak"] = max(output)
        group["iou"] = group["overlap"] / group["union"] if group["union"] else None
        group["effect_abs_p95"] = percentile(group.pop("residual"))
        group["effect_rel_p95"] = percentile(group.pop("relative"))
    return regions


def resize_analysis(output, driver):
    report = {"routes": {}, "signals": {}, "parity": {}, "failures": []}
    samples = {}
    for mode in ("forward", "deferred"):
        for size in (128, 256):
            label = f"{mode}_{size}"
            case = output / label
            info = manifest(case, driver, mode)
            records = info["records"]
            report["failures"].extend(renderer_errors(case, driver))
            warnings = (case / "engine.log").read_text(encoding="utf-8", errors="replace")
            resize_warning = "UPDATE_ALWAYS must have an atlas size of 256" in warnings
            if info.get("initial_reflection_size") != size or resize_warning != (size == 128):
                report["failures"].append(f"missing expected actual resize evidence: {label}")
            samples[label] = {}
            for stage in RESIZE_STAGES:
                key = f"{stage}_A"
                item = records[key]
                actual = route(item["markers"])
                report["routes"][f"{label}/{stage}"] = actual
                if actual != mode or item["size"] != [192, 120]:
                    report["failures"].append(f"unexpected route or capture size: {label}/{stage}")
                if stage == "emissive_always" or stage.startswith("always"):
                    faces = item.get("reflection_faces", [])
                    if {face["face"] for face in faces if route(face["opaque"]) == "forward"} != set(range(6)):
                        report["failures"].append(f"missing actual capture faces: {label}/{stage}")
                samples[label][stage] = read(case, key, records)
            phases = samples[label]
            static = resize_delta(phases["before_probe"], phases["static_probe"])
            dynamic = resize_delta(phases["before_probe"], phases["emissive_always"])
            negative = resize_delta(phases["emissive_always"], phases["always_light_off"])
            repeated = resize_delta(phases["always_light_on"], phases["always_light_restored"])
            report["signals"][label] = {
                "resize_warning": resize_warning,
                "static": static,
                "emissive_always": dynamic,
                "lights_off": negative,
                "repeat": repeated,
            }
            if any(static[corner]["affected_pixels"] < 25 for corner in ("top_right", "bottom_left")):
                report["failures"].append(f"static probe was not visibly published: {label}")
            if any(dynamic[corner]["affected_pixels"] < 25 for corner in ("top_right", "bottom_left")):
                report["failures"].append(f"realtime probe was not visibly published without the local lights: {label}")
            if negative["all"]["peak"] > ABS_FLOOR or repeated["all"]["peak"] > ABS_FLOOR:
                report["failures"].append(f"negative control or relight repeat differs: {label}")
        resized, native = (samples[f"{mode}_{size}"] for size in (128, 256))
        parity = resize_delta(
            resized["always_light_off"],
            resized["always_light_on"],
            (native["always_light_off"], native["always_light_on"]),
        )
        report["parity"][mode] = parity
        for corner in ("all", "top_right", "bottom_left"):
            group = parity[corner]
            if (
                group["affected_pixels"] < 25
                or group["iou"] is None
                or group["iou"] < IOU_LIMIT
                or (group["effect_abs_p95"] > ABS_FLOOR and group["effect_rel_p95"] > REL_LIMIT)
            ):
                report["failures"].append(f"resized atlas differs from native reference: {mode}/{corner}")
    return report


def trace_file(case, record):
    samples = array.array("f")
    samples.frombytes((case / record["trace_file"]).read_bytes())
    if len(samples) != math.prod(record["trace_size"]) * 4 or any(not math.isfinite(value) for value in samples):
        raise ValueError(f"Invalid SSR trace evidence: {case}/{record['trace_file']}")
    return samples


def effective_file(case, record):
    samples = array.array("f")
    samples.frombytes((case / record["effective_file"]).read_bytes())
    if len(samples) != math.prod(record["size"]) * 4 or any(not math.isfinite(value) for value in samples):
        raise ValueError(f"Invalid SSR material-alpha evidence: {case}/{record['effective_file']}")
    return samples


def delta_metrics(f0, f1, d0, d1):
    groups = {
        key: {
            "total": 0,
            "reference_pixels": 0,
            "intersection": 0,
            "union": 0,
            "relative": [],
            "abs": [],
            "quiet_abs": [],
        }
        for key in ("all", "lower")
    }
    width = 192
    for i in range(0, len(f0), 12):
        first = [f1[i + k] - f0[i + k] for k in range(3)]
        second = [d1[i + k] - d0[i + k] for k in range(3)]
        f, d = max(map(abs, first)), max(map(abs, second))
        error = max(abs(a - b) for a, b in zip(first, second))
        for key in ("all", "lower") if i // (12 * width) >= 60 else ("all",):
            group = groups[key]
            group["total"] += 1
            group["reference_pixels"] += f > ABS_FLOOR
            group["intersection"] += min(f, d) > ABS_FLOOR
            group["union"] += max(f, d) > ABS_FLOOR
            if f > ABS_FLOOR:
                group["abs"].append(error)
                group["relative"].append(error / f)
            else:
                group["quiet_abs"].append(error)
    for group in groups.values():
        group["iou"] = group["intersection"] / group["union"] if group["union"] else None
        group["abs_p95"] = percentile(group.pop("abs"))
        group["quiet_abs_p95"] = percentile(group.pop("quiet_abs"))
        group["relative_p95"] = percentile(group.pop("relative"))
    return groups


def ssr_analysis(output, driver, half, lifecycle):
    passes = {"forward": output / "forward", "deferred": output / "deferred"}
    records = {mode: manifest(path, driver, mode)["records"] for mode, path in passes.items()}
    report = {"half_resolution": half, "route": {}, "trace": {}, "effect": {}, "failures": []}
    mode_trace = {}
    for mode, case in passes.items():
        report["failures"].extend(renderer_errors(case, driver))
        stages = SSR_STAGES + (SSR_LIFECYCLE + (SSR_TINY if half else ()) if lifecycle else ())
        for stage in stages:
            for view in "AB":
                key = f"{stage}_{view}"
                item = records[mode][key]
                actual = route(item["markers"])
                report["route"][f"{mode}/{key}"] = actual
                active_marker = "Process SSR" in item["markers"]
                warm = stage not in {"ssr_first", "odd_first", "cut_first", "half_recover_first"}
                enabled = (
                    stage in {"ssr_first", "ssr_only", "ssr_only_repeat", "ssr_and_probe"}
                    or view == "B"
                    and stage
                    in {
                        "ssr_moved_B",
                        "odd_first",
                        "odd_warm",
                        "cut_first",
                        "cut_warm",
                        "half_recover_first",
                        "half_recovered",
                        "transparent_restored",
                    }
                )
                tiny = view == "B" and stage == "half_axis_one"
                size = [1, 121] if tiny else [193, 121] if view == "B" and stage not in SSR_STAGES else [192, 120]
                output_size = [2, 242] if tiny else size
                expected_route = "forward" if tiny else mode
                if (
                    actual == "unobserved"
                    or item["size"] != size
                    or item.get("output_size") != output_size
                    or warm
                    and actual != expected_route
                    or warm
                    and active_marker != enabled
                ):
                    report["failures"].append(f"route/trace marker: {mode}/{key}")
                # Cached buffers can remain allocated after disabling the effect. Only
                # data paired with an actual Process SSR marker counts as fresh.
                if not enabled or not active_marker:
                    continue
                expected_size = [size[0] // 2, size[1] // 2] if half else size
                if item.get("trace_size") != expected_size or item.get("half_resolve") != half:
                    report["failures"].append(f"trace dimensions/resolve: {mode}/{key}")
                    continue
                samples = trace_file(case, item)
                mode_trace[(mode, key)] = samples
                hits = [i for i in range(0, len(samples), 4) if samples[i] > 0.01]
                partial_colors = [samples[i + 2] for i in hits if samples[i] < 0.999 and samples[i + 2] > ABS_FLOOR]
                roughness = {}
                for target in (0.60, 0.65, 0.70):
                    indexes = [i for i in range(0, len(samples), 4) if abs(samples[i + 3] - target) <= 0.008]
                    roughness[str(target)] = {
                        "pixels": len(indexes),
                        "hits": sum(samples[i] > 0.01 for i in indexes),
                        "alpha_p95": percentile([samples[i] for i in indexes]),
                    }
                report["trace"][f"{mode}/{key}"] = {
                    "pixels": len(samples) // 4,
                    "hits": len(hits),
                    "hit_alpha_p95": percentile([samples[i] for i in hits]),
                    "partial_colored_hits": len(partial_colors),
                    "roughness": roughness,
                    "hit_mip_max": max((samples[i + 1] for i in hits), default=0.0),
                    "hit_color_max": max((samples[i + 2] for i in hits), default=0.0),
                }
                if warm and (len(hits) < 25 or len(hits) == len(samples) // 4 or not partial_colors):
                    report["failures"].append(f"trace lacks real hit/miss/color evidence: {mode}/{key}")
                if stage == "ssr_only" and any(item["pixels"] < 25 for item in roughness.values()):
                    report["failures"].append(f"missing roughness cohort: {mode}/{key}")
    for stage in ("ssr_only", "ssr_and_probe", "ssr_moved_B"):
        for view in "AB" if stage != "ssr_moved_B" else "B":
            key = f"{stage}_{view}"
            if ("forward", key) not in mode_trace or ("deferred", key) not in mode_trace:
                continue
            f, d = (mode_trace[mode, key] for mode in passes)
            pairs = [(f[i] > 0.01, d[i] > 0.01) for i in range(0, len(f), 4)]
            union = sum(a or b for a, b in pairs)
            hit_iou = sum(a and b for a, b in pairs) / union if union else 0.0
            mip_delta = percentile([
                abs(f[i + 1] - d[i + 1]) for i in range(0, len(f), 4) if f[i] > 0.01 and d[i] > 0.01
            ])
            report["trace"][f"comparison/{key}"] = {"hit_iou": hit_iou, "normalized_mip_abs_p95": mip_delta}
            if hit_iou < IOU_LIMIT or mip_delta is None or mip_delta > 1 / 255:
                report["failures"].append(f"trace parity: {key}")
    for base, stage in (("ssr_off", "ssr_only"), ("probe_only", "ssr_and_probe")):
        for view in "AB":
            key = f"{stage}_{view}"
            values = [
                read(passes[mode], f"{label}_{view}", records[mode]) for mode in passes for label in (base, stage)
            ]
            groups = delta_metrics(*values)
            report["effect"][key] = groups
            lower = groups["lower"]
            if (
                lower["reference_pixels"] < 25
                or lower["iou"] < IOU_LIMIT
                or (lower["relative_p95"] > REL_LIMIT and lower["abs_p95"] > ABS_FLOOR)
            ):
                report["failures"].append(f"empty or divergent SSR contribution: {key}")
    for mode, case in passes.items():
        trace = mode_trace.get((mode, "ssr_moved_B_B"))
        if trace is None:
            continue
        effective = effective_file(case, records[mode]["ssr_moved_B_B"])
        forward_trace = mode_trace.get(("forward", "ssr_moved_B_B"))
        if forward_trace is None:
            continue
        forward_effective = effective_file(passes["forward"], records["forward"]["ssr_moved_B_B"])
        live = read(case, "ssr_moved_B_B", records[mode])
        miss = read(case, "ssr_moved_B_off_B", records[mode])
        without_probe = read(case, "ssr_moved_B_no_probe_B", records[mode])
        w, h = records[mode]["ssr_moved_B_B"]["trace_size"]
        residual, probe_effect = [], []
        raw_only = 0
        deferred_alpha_on_reference_miss = 0
        for y in range(64, 117):
            for x in range(3, 189):
                sx, sy = x * w // 192, y * h // 120
                if any(
                    forward_trace[(yy * w + xx) * 4] > 0.001
                    for yy in range(max(0, sy - 1), min(h, sy + 2))
                    for xx in range(max(0, sx - 1), min(w, sx + 2))
                ):
                    continue
                pixel = (y * 192 + x) * 12
                if miss[pixel + 5] <= 0 or without_probe[pixel + 5] <= 0:
                    continue
                effect = max(abs(miss[pixel + k] - without_probe[pixel + k]) for k in range(3))
                if effect <= ABS_FLOOR:
                    continue
                raw_only += 1
                alpha_pixel = (y * 192 + x) * 4
                # The reference must miss at both the producer and the actual
                # filtered material sample. Do not hide a candidate-only hit.
                if forward_effective[alpha_pixel] > 1e-6:
                    continue
                if effective[alpha_pixel] > 1e-6:
                    deferred_alpha_on_reference_miss += 1
                probe_effect.append(effect)
                residual.append(max(abs(live[pixel + k] - miss[pixel + k]) for k in range(3)))
        err = percentile(residual)
        report["effect"][f"{mode}/miss_probe_fallback"] = {
            "nonempty_pixels": len(residual),
            "raw_only_candidates": raw_only,
            "candidate_hits_on_reference_miss": deferred_alpha_on_reference_miss,
            "abs_residual_p95": err,
            "abs_probe_effect_p95": percentile(probe_effect),
        }
        if len(residual) < 25 or err > ABS_FLOOR or deferred_alpha_on_reference_miss:
            report["failures"].append(f"miss does not reproduce probe contribution: {mode}")
    return report


def timing_report(args, output):
    report = {
        "binary_sha256": sha(args.exe),
        "size": [1920, 1080],
        "ssr_static_probe": args.ssr_timing_probe,
        "runs": [],
        "groups": {},
        "failures": [],
    }
    order = SSR_TIMING_ORDER if args.effect == "ssr" else TIMING_ORDER
    resolutions = args.ssr_resolution if args.effect == "ssr" else ["probe"]
    for round_index in range(args.rounds):
        for driver in args.drivers:
            for lights in args.lights:
                for resolution in resolutions:
                    for cell in order[round_index % len(order)]:
                        key = f"{driver}-{resolution}-{lights}-r{round_index + 1}-{cell}"
                        print(key, flush=True)
                        letter, probe = cell.split("-")
                        mode = "forward" if letter == "F" else "deferred"
                        result = run(
                            args, driver, output / key, mode, lights=lights, probe=probe, half=resolution == "half"
                        )
                        report["failures"].extend(renderer_errors(output / key, driver))
                        rows = result["timing"]
                        routes = {
                            name: sum(row["route"] == name for row in rows)
                            for name in ("forward", "deferred", "unobserved")
                        }
                        ssr_frames = sum(row.get("ssr", False) for row in rows)
                        expected_ssr = args.effect == "ssr" and probe == "on"
                        if (
                            len(rows) != args.frames
                            or routes[mode] < 0.95 * len(rows)
                            or expected_ssr
                            and ssr_frames < 0.95 * len(rows)
                            or not expected_ssr
                            and ssr_frames
                        ):
                            report["failures"].append(key)
                        stats = {}
                        for metric in TIMING_FIELDS:
                            values = [row[metric] for row in rows if metric in row]
                            stats[metric] = {
                                "n": len(values),
                                "p50": percentile(values.copy(), 0.5),
                                "p95": percentile(values),
                            }
                        faces = [row["reflection_faces"] for row in rows if "reflection_faces" in row]
                        filters = sum(row.get("reflection_filters", 0) for row in rows)
                        if stats["frame_gpu_ms"]["n"] < 0.95 * len(rows):
                            report["failures"].append(f"insufficient whole-frame GPU timing: {key}")
                        report["runs"].append({
                            "driver": driver,
                            "lights": lights,
                            "resolution": resolution,
                            "cell": cell,
                            "round": round_index + 1,
                            "ssr_frames": ssr_frames,
                            "probe_faces": sum(faces),
                            "probe_filters": filters,
                            "frames_with_probe_capture": sum(bool(count) for count in faces),
                            "adapter": result["adapter"],
                            "routes": routes,
                            "stats": stats,
                        })
                        save(output / "timing.json", report)
    for driver in args.drivers:
        for lights in args.lights:
            for resolution in resolutions:
                bucket = report["groups"][f"{driver}/{resolution}/{lights}"] = {}
                for cell in order[0]:
                    rows = [
                        r
                        for r in report["runs"]
                        if (r["driver"], r["lights"], r["resolution"], r["cell"]) == (driver, lights, resolution, cell)
                    ]
                    entry = bucket[cell] = {}
                    for metric in TIMING_FIELDS:
                        entry[metric] = {}
                        for q in ("p50", "p95"):
                            values = [r["stats"][metric][q] for r in rows if r["stats"][metric][q] is not None]
                            entry[metric][q] = (
                                {"median": statistics.median(values), "same_path_span": max(values) - min(values)}
                                if values
                                else None
                            )
    save(output / "timing.json", report)
    return report


def save(file, report):
    file.write_text(json.dumps(report, indent=2, allow_nan=False) + "\n", encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exe", type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--drivers", nargs="+", choices=("d3d12", "vulkan"), default=["d3d12", "vulkan"])
    parser.add_argument("--effect", choices=("probe", "ssr"), default="probe")
    parser.add_argument("--ssr-resolution", nargs="+", choices=("full", "half"), default=["full", "half"])
    parser.add_argument(
        "--ssr-lifecycle", action="store_true", help="capture odd, axis-one, camera and transparent boundaries"
    )
    parser.add_argument("--probe-eviction", action="store_true", help="capture a true full single-slot atlas eviction")
    parser.add_argument(
        "--probe-resize", action="store_true", help="compare a rebuilt 128-to-256 capture atlas to native 256"
    )
    parser.add_argument(
        "--ssr-timing-probe", action="store_true", help="keep the same static probe in all SSR timing cells"
    )
    parser.add_argument("--phase", choices=("capture", "timing"), default="capture")
    parser.add_argument(
        "--lights",
        nargs="+",
        type=int,
        choices=(0, 1, 64),
        default=[1, 64],
        help="0 has no lights, 1 is one sun, and 64 adds 64 Omni lights to the sun",
    )
    parser.add_argument("--rounds", type=int, default=4)
    parser.add_argument("--frames", type=int, default=120)
    parser.add_argument("--warmup", type=int, default=150)
    parser.add_argument("--analyze-only", action="store_true")
    args = parser.parse_args()
    if args.ssr_lifecycle and (args.effect != "ssr" or args.phase != "capture"):
        parser.error("--ssr-lifecycle requires SSR capture")
    if args.probe_eviction and (args.effect != "probe" or args.phase != "capture"):
        parser.error("--probe-eviction requires probe capture")
    if args.probe_resize and (args.effect != "probe" or args.phase != "capture" or args.probe_eviction):
        parser.error("--probe-resize requires independent probe capture")
    if args.ssr_timing_probe and (args.effect != "ssr" or args.phase != "timing"):
        parser.error("--ssr-timing-probe requires SSR timing")
    if args.analyze_only and args.phase != "capture":
        parser.error("--analyze-only requires capture")
    if not args.analyze_only and (not args.exe or not args.exe.is_file()):
        parser.error("a built --exe is required")
    if args.rounds < 4 or args.frames < 1 or args.warmup < 1:
        parser.error("use at least four rounds and positive frame/warmup counts")
    output = args.output.resolve()
    if args.exe:
        args.exe = args.exe.resolve()
    output.mkdir(parents=True, exist_ok=True)
    if args.phase == "timing":
        return int(bool(timing_report(args, output)["failures"]))
    failures = []
    if args.probe_resize:
        for driver in args.drivers:
            root = output / driver / "resize"
            if not args.analyze_only:
                for mode in ("forward", "deferred"):
                    for atlas_size in (128, 256):
                        run(args, driver, root / f"{mode}_{atlas_size}", mode, atlas_size=atlas_size)
            report = resize_analysis(root, driver)
            if args.exe:
                report["binary_sha256"] = sha(args.exe)
            save(root / "analysis.json", report)
            failures.extend(report["failures"])
        return int(bool(failures))
    if args.probe_eviction:
        for driver in args.drivers:
            root = output / driver / "eviction"
            if not args.analyze_only:
                for mode in ("forward", "deferred"):
                    run(args, driver, root / mode, mode)
            report = eviction_analysis(root, driver)
            if args.exe:
                report["binary_sha256"] = sha(args.exe)
            save(root / "analysis.json", report)
            failures.extend(report["failures"])
        return int(bool(failures))
    if args.effect == "ssr":
        for driver in args.drivers:
            for resolution in args.ssr_resolution:
                half = resolution == "half"
                root = output / driver / resolution
                if not args.analyze_only:
                    for mode in ("forward", "deferred"):
                        run(args, driver, root / mode, mode, half=half)
                report = ssr_analysis(root, driver, half, args.ssr_lifecycle)
                if args.exe:
                    report["binary_sha256"] = sha(args.exe)
                save(root / "analysis.json", report)
                failures.extend(report["failures"])
        return int(bool(failures))
    for driver in args.drivers:
        if not args.analyze_only:
            for mode, reverse in (("forward", False), ("deferred", False), ("deferred", True)):
                name = mode + ("_reverse" if reverse else "")
                run(args, driver, output / driver / name, mode, reverse=reverse)
        report = capture_analysis(output, driver)
        if args.exe:
            report["binary_sha256"] = sha(args.exe)
        save(output / driver / "analysis.json", report)
        failures.extend(report["failures"])
    return int(bool(failures))


if __name__ == "__main__":
    sys.exit(main())
