"""Run the stock project with a real Windows RenderingDevice; Python 3.8+."""

import argparse
import array
import collections
import hashlib
import json
import math
import os
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from datetime import datetime
from pathlib import Path

HERE = Path(__file__).resolve().parent
DEFAULT_EXE = HERE.parents[1] / "bin" / "godot.windows.editor.x86_64.exe"
PATH_SETTING = "renderer/forward_plus/opaque_shading"
PROJECT_FILES = ("project.godot", "benchmark.tscn", "benchmark.gd")
HDR_P95_LIMIT = 0.02


def get_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exe", type=Path, default=DEFAULT_EXE)
    parser.add_argument("--output", type=Path, help="new or empty output directory")
    parser.add_argument("--mode", choices=("forward", "deferred", "both"), default="both")
    parser.add_argument("--phase", choices=("timing", "capture", "all"), default="timing")
    parser.add_argument("--lights", type=int, nargs="+", choices=(0, 1, 64, 256))
    parser.add_argument(
        "--scene",
        choices=(
            "opaque",
            "transparent",
            "fallback",
            "sun",
            "sun-shadow",
            "omni-shadow",
            "spot-shadow",
            "terrain",
            "combined",
            "environment",
        ),
        default="opaque",
    )
    parser.add_argument("--driver", choices=("vulkan", "d3d12"), default="vulkan")
    parser.add_argument("--radiance-layout", choices=("array", "2d"), help="force the sky octahedral texture layout")
    parser.add_argument("--environment-sun", action="store_true", help="add a sun to the environment fixture")
    parser.add_argument(
        "--combined-reflections",
        action="store_true",
        help="enable a static local probe and half-resolution SSR in combined",
    )
    parser.add_argument(
        "--ssao", action="store_true", help="enable SSAO and verify its marker and linear HDR contribution"
    )
    parser.add_argument(
        "--ssao-contact-fixture",
        action="store_true",
        help="add a recessed contact corner and enable direct-light AO response for quality captures",
    )
    parser.add_argument("--ssao-quality", choices=("very-low", "low", "medium", "high", "ultra"), default="medium")
    parser.add_argument(
        "--ssao-full-size", action="store_true", help="compute the intermediate SSAO buffers at full quality resolution"
    )
    parser.add_argument("--size", help="internal WIDTHxHEIGHT (default 1920x1080, smoke 320x180)")
    parser.add_argument("--warmup", type=int)
    parser.add_argument("--frames", type=int, help="distinct timed submissions per configuration")
    parser.add_argument(
        "--batch-size", type=int, default=128, help="static viewport submissions between main-loop yields"
    )
    parser.add_argument("--repeat", type=int, default=1, help="alternate the A/B order between repeats")
    parser.add_argument("--timeout", type=float, default=300, help="seconds per engine invocation")
    parser.add_argument(
        "--with-glass",
        action="store_true",
        help="draw two overlapping transparent panes in the directional shadow test",
    )
    parser.add_argument(
        "--two-suns",
        action="store_true",
        help="add a second shadowed directional light with a different direction and color",
    )
    parser.add_argument("--contact-shadows", action="store_true", help="test screen-space directional contact shadows")
    parser.add_argument(
        "--raw-terrain",
        action="store_true",
        help="supply a registered RD indexed indirect terrain instead of a Terrain3D MultiMesh",
    )
    parser.add_argument(
        "--soft-shadows", action="store_true", help="use a finite angular/physical emitter in a shadow scene"
    )
    parser.add_argument("--omni-dual-paraboloid", action="store_true", help="use a dual-paraboloid omni shadow map")
    parser.add_argument(
        "--verify-lights",
        action="store_true",
        help="capture each single-light response and check its sum against the all-lights ROI",
    )
    parser.add_argument(
        "--allow-legacy-forward",
        action="store_true",
        help="allow the stock Render Opaque Pass marker for a requested Forward run",
    )
    parser.add_argument("--smoke", action="store_true", help="use a small viewport and short run")
    args = parser.parse_args(argv)
    args.lights = list(dict.fromkeys(args.lights or ([1] if args.smoke else [1, 64, 256])))
    args.warmup = 180 if args.warmup is None else args.warmup
    args.frames = (12 if args.smoke else 300) if args.frames is None else args.frames
    try:
        args.width, args.height = map(int, (args.size or ("320x180" if args.smoke else "1920x1080")).lower().split("x"))
    except ValueError:
        parser.error("--size must be WIDTHxHEIGHT")
    if (
        args.width < 32
        or args.height < 32
        or args.warmup < 0
        or args.frames < 1
        or args.repeat < 1
        or args.batch_size < 1
        or args.timeout <= 0
    ):
        parser.error("use dimensions >= 32, warmup >= 0, and positive frames/repeat/batch-size/timeout")
    if args.with_glass and args.scene not in ("sun-shadow", "environment"):
        parser.error("--with-glass requires sun-shadow or environment")
    if args.two_suns and args.scene not in ("sun", "sun-shadow", "combined"):
        parser.error("--two-suns requires a directional light scene")
    if args.contact_shadows and args.scene not in ("sun-shadow", "combined"):
        parser.error("--contact-shadows requires sun-shadow or combined")
    if args.combined_reflections and args.scene != "combined":
        parser.error("--combined-reflections requires --scene combined")
    if args.raw_terrain and args.scene not in ("terrain", "combined"):
        parser.error("--raw-terrain requires terrain or combined")
    if args.soft_shadows and args.scene not in ("sun-shadow", "omni-shadow", "spot-shadow", "combined"):
        parser.error("--soft-shadows requires a shadow scene")
    if args.omni_dual_paraboloid and args.scene != "omni-shadow":
        parser.error("--omni-dual-paraboloid requires --scene omni-shadow")
    if args.verify_lights and args.phase == "timing":
        parser.error("--verify-lights requires --phase capture or --phase all")
    args.exe = args.exe.expanduser().resolve()
    if not args.exe.is_file():
        parser.error(f"engine executable not found: {args.exe}")
    if sys.platform != "win32":
        parser.error("the accepted benchmark host is Windows")
    return args


def save_json(path, value):
    path.write_text(json.dumps(value, indent=2, allow_nan=False) + "\n", encoding="utf-8")


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def output_dir(path):
    if path is not None:
        path = path.expanduser().resolve()
        path.mkdir(parents=True, exist_ok=True)
        if any(path.iterdir()):
            raise ValueError(f"output directory must be empty: {path}")
        return path
    base = HERE / "results"
    base.mkdir(exist_ok=True)
    prefix = datetime.now().strftime("%Y%m%d-%H%M%S-")
    return Path(tempfile.mkdtemp(prefix=prefix, dir=str(base)))


def percentile(sorted_values, fraction):
    rank = (len(sorted_values) - 1) * fraction
    lower = int(rank)
    upper = min(lower + 1, len(sorted_values) - 1)
    return sorted_values[lower] + (sorted_values[upper] - sorted_values[lower]) * (rank - lower)


def summarize(values, divisor=1.0):
    values = sorted(values)
    return {
        "n": len(values),
        "p50": percentile(values, 0.50) / divisor,
        "p95": percentile(values, 0.95) / divisor,
        "min": values[0] / divisor,
        "max": values[-1] / divisor,
    }


def summarize_timing(rows):
    groups = collections.defaultdict(list)
    for frame in rows:
        groups[frame["path"]].append(frame)
    result = {}
    for path, frames in groups.items():
        segments = collections.defaultdict(list)
        for frame in frames:
            for segment, value in frame["segments"].items():
                segments[segment[:-3]].append(value)
        gaps = [frame["cpu_submit_gap_us"] for frame in frames if frame["cpu_submit_gap_us"] >= 0]
        in_batch_gaps = [
            frame["cpu_submit_gap_us"]
            for frame in frames
            if frame["cpu_submit_gap_us"] >= 0 and not frame["yield_before_submit"]
        ]
        result[path] = {
            "gpu_ms": summarize([frame["gpu_ns"] for frame in frames], 1e6),
            "cpu_ms": summarize([frame["cpu_us"] for frame in frames], 1e3),
            "cpu_submit_gap_ms": summarize(gaps, 1e3) if gaps else None,
            "cpu_in_batch_submit_gap_ms": summarize(in_batch_gaps, 1e3) if in_batch_gaps else None,
            "yield_boundary_samples": sum(frame["yield_before_submit"] for frame in frames),
            "segments_gpu_ms": {name: summarize(values, 1e6) for name, values in segments.items()},
        }
    return result


def read_timing(directory, args):
    with (directory / "frames.jsonl").open(encoding="utf-8") as stream:
        rows = [json.loads(line) for line in stream if line.strip()]
    serials = [row["submit_serial"] for row in rows]
    if len(rows) != args.frames or serials != sorted(set(serials)):
        raise ValueError("timing rows do not contain the requested number of ordered distinct submissions")
    if any(row["gpu_ns"] <= 0 or row["cpu_us"] < 0 for row in rows):
        raise ValueError("invalid viewport timestamp difference")
    return rows


def clean_project_copies(projects):
    # Godot changes its process CWD for --path. Finish all subprocesses before
    # deleting project trees and allow transient Windows directory leases to expire.
    pending = {}
    for directory, project in projects:
        if (
            project.is_symlink()
            or project.resolve().parent != directory.resolve()
            or not project.name.startswith("project-")
        ):
            raise ValueError("temporary project resolved outside its run directory")
        pending[project] = None
    deadline = time.monotonic() + 4.0
    while pending:
        for project in list(pending):
            try:
                shutil.rmtree(project)
            except FileNotFoundError:
                pass
            except PermissionError as error:
                pending[project] = str(error)
                continue
            del pending[project]
        if not pending or time.monotonic() >= deadline:
            break
        time.sleep(0.2)
    return [{"project": str(project), "error": error} for project, error in pending.items()]


def run_engine(args, directory, request, count, phase, project_copies):
    directory.mkdir()
    config = {
        "width": args.width,
        "height": args.height,
        "lights": count,
        "mode": phase,
        "scene": args.scene,
        "frames": args.frames,
        "driver": args.driver,
        "environment_sun": args.environment_sun,
        "ssao": args.ssao,
        "ssao_contact_fixture": args.ssao_contact_fixture,
        "ssao_quality": args.ssao_quality,
        "ssao_half_size": not args.ssao_full_size,
        "warmup": args.warmup,
        "timing_batch_size": args.batch_size,
        "verify_lights": args.verify_lights and phase == "capture",
        "contact_shadows": args.contact_shadows,
        "raw_terrain": args.raw_terrain,
        "two_suns": args.two_suns,
        "with_glass": args.with_glass,
        "soft_shadows": args.soft_shadows,
        "omni_dual_paraboloid": args.omni_dual_paraboloid,
    }
    if args.combined_reflections:
        config["combined_reflections"] = True
    legacy_allowed = args.allow_legacy_forward and request == "forward"
    expected = "forward" if request == "forward" or args.scene == "fallback" else "deferred"
    env = dict(os.environ)
    env.pop("GONGGONG_WORKSPACE", None)
    env["DEFERRED_BENCHMARK_OUTPUT"] = str(directory)
    env["DEFERRED_BENCHMARK_CONFIG"] = json.dumps(config)
    startup = subprocess.STARTUPINFO()
    startup.dwFlags |= subprocess.STARTF_USESHOWWINDOW
    startup.wShowWindow = 0
    project = Path(tempfile.mkdtemp(prefix="project-", dir=str(directory)))
    project_copies.append((directory, project))
    terrain_script = "raw_terrain_fixture.gd" if args.raw_terrain else "terrain_fixture.gd"
    files = PROJECT_FILES + ((terrain_script,) if args.scene in ("terrain", "combined") else ())
    if args.scene == "environment":
        files += ("environment_fixture.gd",)
    for filename in files:
        shutil.copyfile(HERE / filename, project / filename)
    settings = project / "project.godot"
    source = settings.read_text(encoding="utf-8")
    configured = "{}={}".format(PATH_SETTING, int(request == "deferred"))
    if source.count(PATH_SETTING + "=0") != 1:
        raise ValueError("expected one benchmark path setting in project.godot")
    if args.radiance_layout:
        layout_setting = (
            "reflections/sky_reflections/texture_array_reflections=" + str(args.radiance_layout == "array").lower()
        )
        source = source.replace("[rendering]\n", "[rendering]\n" + layout_setting + "\n", 1)
    if args.ssao:
        quality = ("very-low", "low", "medium", "high", "ultra").index(args.ssao_quality)
        half_size = str(not args.ssao_full_size).lower()
        source = source.replace(
            "[rendering]\n",
            f"[rendering]\nenvironment/ssao/quality={quality}\nenvironment/ssao/half_size={half_size}\n",
            1,
        )
    if args.contact_shadows:
        source = source.replace("[rendering]\n", "[rendering]\nlights_and_shadows/contact_shadow/enabled=true\n", 1)
    if args.combined_reflections:
        source = source.replace("[rendering]\n", "[rendering]\nenvironment/screen_space_reflection/half_size=true\n", 1)
    settings.write_text(source.replace(PATH_SETTING + "=0", configured), encoding="utf-8")
    (directory / "project.godot").write_text(settings.read_text(encoding="utf-8"), encoding="utf-8")
    command = [
        str(args.exe),
        "--path",
        str(project),
        "--rendering-method",
        "forward_plus",
        "--rendering-driver",
        args.driver,
        "--audio-driver",
        "Dummy",
        "--disable-render-loop",
        "--gpu-profile",
        "--max-fps",
        "0",
        "--log-file",
        str(directory / "engine.log"),
    ]
    save_json(directory / "invocation.json", {"command": command, "config": config, "expected_path": expected})
    with (directory / "process.log").open("wb") as log:
        proc = subprocess.run(
            command,
            cwd=directory,
            env=env,
            stdout=log,
            stderr=subprocess.STDOUT,
            startupinfo=startup,
            timeout=args.timeout,
            check=False,
        )
    logs = "\n".join(
        path.read_text(encoding="utf-8", errors="replace")
        for path in (directory / "process.log", directory / "engine.log")
        if path.exists()
    )
    engine_error = next(
        (line for line in logs.splitlines() if line.lstrip().startswith(("ERROR:", "SCRIPT ERROR:"))), None
    )
    if proc.returncode != 0 or engine_error:
        raise ValueError(
            "engine exit {}: {}; see {}".format(
                proc.returncode, engine_error or "abnormal exit", directory / "engine.log"
            )
        )
    manifest = json.loads((directory / "run.json").read_text(encoding="utf-8"))
    if manifest.get("failure"):
        raise ValueError(manifest["failure"])
    if (manifest.get("renderer"), manifest.get("driver")) != ("forward_plus", args.driver):
        raise ValueError("run did not use the requested Forward+ backend")
    if manifest["requested"] != int(request == "deferred"):
        raise ValueError("candidate did not retain the requested project setting")
    result = {"adapter": manifest["adapter"]}
    terrain_marker = ("Deferred" if expected == "deferred" else "Forward") + " Terrain Indirect"
    if phase == "timing":
        rows = read_timing(directory, args)
        if args.combined_reflections and any("SSR Result Ready" not in row["marker_start_ns"] for row in rows):
            raise ValueError("missing current-frame SSR result in measured combined frames")
        if any(("Process SSAO" in row["marker_start_ns"]) != args.ssao for row in rows):
            raise ValueError("SSAO marker differs from the requested setting in a measured frame")
        if args.scene in ("terrain", "combined") and any(terrain_marker not in row["marker_start_ns"] for row in rows):
            raise ValueError("expected the real terrain indirect submission in every measured frame")
        counts = dict(collections.Counter(row["path"] for row in rows))
        if counts != manifest["path_counts"]:
            raise ValueError("manifest path counts differ from raw timing rows")
        result.update({
            "path_counts": counts,
            "timing": summarize_timing(rows),
            "rd_memory_at_warmup_bytes": manifest["rd_memory_at_warmup_bytes"],
            "rd_peak_after_submit_bytes": manifest["rd_peak_after_submit_bytes"],
            "rd_memory_at_end_bytes": manifest["rd_memory_at_end_bytes"],
        })
    else:
        capture_markers = manifest["capture_frame"]["marker_start_ns"]
        if args.combined_reflections:
            evidence = manifest.get("combined_probe_evidence", {})
            evidence["engine_log_filter_step_markers"] = (
                (directory / "engine.log")
                .read_text(encoding="utf-8", errors="replace")
                .count("Post-Process ReflectionProbe, Step ")
            )
            capture_or_filter = (
                evidence.get("forward_capture_markers")
                or evidence.get("filter_steps")
                or evidence["engine_log_filter_step_markers"]
            )
            if (
                "SSR Result Ready" not in capture_markers
                or not capture_or_filter
                or not evidence.get("mask_control", {}).get("changed_samples")
            ):
                raise ValueError(f"combined capture did not observe the required reflection evidence: {evidence}")
            result["combined_probe_evidence"] = evidence
        if ("Process SSAO" in capture_markers) != args.ssao:
            raise ValueError("SSAO marker differs from the requested capture setting")
        if args.scene in ("terrain", "combined") and terrain_marker not in capture_markers:
            raise ValueError("missing terrain indirect submission marker in captured frame")
        if args.scene == "combined" and "Shadow Terrain Indirect" not in capture_markers:
            raise ValueError("missing terrain submission in the shadow pass")
        counts = {manifest["capture_frame"]["path"]: 1}
        hdr = read_rgba(directory, *manifest["image_size"])
        alpha = hdr[3::4]
        coverage = sum(value > 0.5 for value in alpha) / len(alpha)
        result.update({
            "path_counts": counts,
            "hdr_stage": manifest["hdr_stage"],
            "roi": manifest["roi"],
            "roi_all_lights": manifest["roi_all_lights"],
            "roi_dark": manifest.get("roi_dark"),
            "roi_verified_lights": manifest.get("roi_verified_lights"),
            "roi_additivity_error": manifest.get("roi_additivity_error"),
            "hdr_alpha_coverage": coverage,
        })
        if args.verify_lights and result["roi_verified_lights"] != count:
            raise ValueError("only {} of {} Omni were verified at the ROI".format(result["roi_verified_lights"], count))
    allowed = {expected}
    if legacy_allowed:
        allowed.add("forward_legacy")
    if set(counts) - allowed:
        result["failure"] = f"expected {expected}, observed {counts}"
    save_json(directory / "summary.json", result)
    return result


def read_rgba(directory, width, height, name="linear-hdr.rgba32f"):
    values = array.array("f")
    raw_path = directory / name
    expected_bytes = width * height * 16
    if raw_path.stat().st_size != expected_bytes:
        raise ValueError(f"invalid linear HDR size: {raw_path}")
    with raw_path.open("rb") as stream:
        values.fromfile(stream, width * height * 4)
    if sys.byteorder != "little":
        values.byteswap()
    if any(not math.isfinite(value) for value in values):
        raise ValueError(f"non-finite pixel in {raw_path}")
    return values


def compare_feature_controls(before, after, forward, deferred, left, right):
    width, height = before["image_size"]
    reports = {}
    shadow_samples = set()
    exposed_terrain = set()
    controls = sorted(k for k in before.keys() | after.keys() if k.endswith("_control"))
    for field in controls:
        if (field in before) != (field in after):
            raise ValueError("feature control missing from one render path")
        if field not in before:
            continue
        feature = before[field]["feature"]
        if after[field]["feature"] != feature:
            raise ValueError("different feature controls on the two render paths")
        name = feature + "-control.rgba32f"
        f_off = read_rgba(forward, width, height, name)
        d_off = read_rgba(deferred, width, height, name)
        relative = []
        intersection = 0
        for y in range(2, height, 4):
            for x in range(2, width, 4):
                i = 4 * (y * width + x)
                f_diff = [f_off[i + c] - left[i + c] for c in range(3)]
                d_diff = [d_off[i + c] - right[i + c] for c in range(3)]
                if feature in ("shadow", "terrain-caster", "contact"):
                    weights = (0.2126, 0.7152, 0.0722)
                    f_effect = sum(v * w for v, w in zip(f_diff, weights))
                    d_effect = sum(v * w for v, w in zip(d_diff, weights))
                else:
                    f_effect = max(map(abs, f_diff))
                    d_effect = max(map(abs, d_diff))
                if max(f_effect, d_effect) <= 0.004:
                    continue
                if min(f_effect, d_effect) > 0.004:
                    intersection += 1
                    if feature == "shadow":
                        shadow_samples.add(i)
                    elif (
                        feature == "terrain"
                        and min(left[i + 3], right[i + 3]) > 0.5
                        and max(f_off[i + 3], d_off[i + 3]) <= 0.5
                    ):
                        exposed_terrain.add(i)
                scale = max(0.05, *left[i : i + 3], *f_off[i : i + 3])
                relative.append(max(abs(a - b) for a, b in zip(f_diff, d_diff)) / scale)
        if not relative:
            raise ValueError("no affected pixels for " + feature)
        overlap = intersection / len(relative)
        difference = summarize(relative)
        reports[feature] = {
            "affected_samples_union": len(relative),
            "mask_iou": overlap,
            "effect_relative_rgb": difference,
            "pass": overlap >= 0.95 and difference["p95"] <= HDR_P95_LIMIT,
        }
    if "shadow" in reports and "terrain" in reports:
        # At these pixels the receiver disappears when the actual terrain is hidden.
        count = len(shadow_samples & exposed_terrain)
        reports["shadow_on_terrain"] = {"sample_stride": 4, "both_paths_samples": count, "pass": count >= 8}
    return reports


def compare_hdr(forward, deferred):
    before = json.loads((forward / "run.json").read_text(encoding="utf-8"))
    after = json.loads((deferred / "run.json").read_text(encoding="utf-8"))
    width, height = before["image_size"]
    if before["image_size"] != after["image_size"] or before["roi"] != after["roi"]:
        raise ValueError("capture dimensions or ROI changed between modes")
    left = read_rgba(forward, width, height)
    right = read_rgba(deferred, width, height)
    # Fixed screen-aligned sampling. Classify high-gradient pixels from Forward alone.
    step = max(1, math.ceil(math.sqrt(width * height / 260000)))
    interior, edges, roi_errors = [], [], []
    alpha_error_max = 0.0
    row_channels = width * 4
    roi_x, roi_y, roi_w, roi_h = before["roi"]
    for y in range(1, height - 1):
        for x in range(1, width - 1):
            in_roi = roi_x <= x < roi_x + roi_w and roi_y <= y < roi_y + roi_h
            sampled = (x - 1) % step == 0 and (y - 1) % step == 0
            if not sampled and not in_roi:
                continue
            index = (y * width + x) * 4
            forward_peak = max(abs(left[index]), abs(left[index + 1]), abs(left[index + 2]))
            relative = max(abs(left[index + c] - right[index + c]) for c in range(3)) / max(0.05, forward_peak)
            alpha_error_max = max(alpha_error_max, abs(left[index + 3] - right[index + 3]))
            if in_roi:
                roi_errors.append(relative)
            if sampled:
                gradient = max(
                    abs(left[index + c] - left[index + offset + c])
                    for offset in (-4, 4, -row_channels, row_channels)
                    for c in range(3)
                )
                (edges if gradient > max(0.025, 0.10 * forward_peak) else interior).append(relative)
    report = {
        "sample_stride": step,
        "interior_relative_rgb": summarize(interior),
        "alpha_coverage_mismatch_pixels": sum((a > 0.5) != (b > 0.5) for a, b in zip(left[3::4], right[3::4])),
        "edge_relative_rgb": summarize(edges) if edges else None,
        "roi_relative_rgb": summarize(roi_errors),
        "alpha_max_absolute": alpha_error_max,
        "goal_p95": HDR_P95_LIMIT,
    }
    report["pass"] = (
        report["alpha_coverage_mismatch_pixels"] == 0
        and report["interior_relative_rgb"]["p95"] <= HDR_P95_LIMIT
        and report["roi_relative_rgb"]["p95"] <= HDR_P95_LIMIT
    )
    if before.get("environment_regions"):
        if before["environment_regions"] != after.get("environment_regions"):
            raise ValueError("environment control regions changed between paths")
        report["environment_regions"] = {}
        for name, (x0, y0, w, h) in before["environment_regions"].items():
            errors = []
            x0, y0, w, h = map(int, (x0, y0, w, h))
            for y in range(y0, y0 + h):
                for x in range(x0, x0 + w):
                    index = 4 * (width * y + x)
                    peak = max(0.05, *left[index : index + 3])
                    errors.append(max(abs(left[index + c] - right[index + c]) for c in range(3)) / peak)
            report["environment_regions"][name] = summarize(errors)
            report["pass"] = report["pass"] and report["environment_regions"][name]["p95"] <= HDR_P95_LIMIT
    report["feature_controls"] = compare_feature_controls(before, after, forward, deferred, left, right)
    report["pass"] = report["pass"] and all(v["pass"] for v in report["feature_controls"].values())
    return report


def repeat_comparison(runs, count):
    pairs = {}
    for run in runs:
        if run["phase"] != "timing" or run["lights"] != count or "failure" in run:
            continue
        expected_path = run["request"]
        path = run["result"]["timing"].get(expected_path)
        if path is not None:
            pairs.setdefault(run["repeat"], {})[expected_path] = path["gpu_ms"]["p50"]
    pairs = [pair for pair in pairs.values() if len(pair) == 2]
    if not pairs:
        return None
    forward = [pair["forward"] for pair in pairs]
    deferred = [pair["deferred"] for pair in pairs]
    delta = statistics.median([pair["forward"] - pair["deferred"] for pair in pairs])
    spread = max(max(forward) - min(forward), max(deferred) - min(deferred))
    separated = min(forward) > max(deferred)
    return {
        "pairs": len(pairs),
        "gpu_p50_forward_minus_deferred_ms": delta,
        "max_same_path_p50_span_ms": spread,
        "gpu_p50_beyond_repeat_noise": (separated and delta > spread) if len(pairs) >= 2 else None,
    }


def main():
    args = get_args()
    output = output_dir(args.output)
    print(f"Output: {output}", flush=True)
    modes = ["forward", "deferred"] if args.mode == "both" else [args.mode]
    phases = ["timing", "capture"] if args.phase == "all" else [args.phase]
    metadata = {
        "engine_exe": str(args.exe),
        "engine_sha256": digest(args.exe),
        "scene": args.scene,
        "size": [args.width, args.height],
        "frames": args.frames,
        "warmup": args.warmup,
        "smoke": args.smoke,
        "timing_batch_size": args.batch_size,
        "runs": [],
        "hdr_comparisons": [],
        "repeat_comparisons": {},
    }
    failures = 0
    project_copies = []
    for repeat in range(1, args.repeat + 1):
        order = modes if repeat % 2 else list(reversed(modes))
        for count in args.lights:
            for phase in phases:
                captured = {}
                for mode in order:
                    directory = output / f"r{repeat}-{mode}-{count:03}-{phase}"
                    entry = {
                        "repeat": repeat,
                        "request": mode,
                        "lights": count,
                        "phase": phase,
                        "directory": directory.name,
                    }
                    print(directory.name, flush=True)
                    try:
                        result = run_engine(args, directory, mode, count, phase, project_copies)
                        entry["result"] = result
                        if result.get("failure"):
                            raise ValueError(result["failure"])
                        if phase == "capture":
                            captured[mode] = directory
                    except (OSError, ValueError, KeyError, subprocess.TimeoutExpired) as error:
                        entry["failure"] = str(error)
                        failures += 1
                        print(f"  FAILED: {error}", file=sys.stderr, flush=True)
                    metadata["runs"].append(entry)
                    save_json(output / "summary.json", metadata)
                if len(captured) == 2:
                    comparison = {"repeat": repeat, "lights": count}
                    try:
                        comparison.update(compare_hdr(captured["forward"], captured["deferred"]))
                        if not comparison["pass"]:
                            failures += 1
                            print("  HDR comparison exceeds P95 goal", file=sys.stderr, flush=True)
                    except (OSError, ValueError) as error:
                        comparison["failure"] = str(error)
                        failures += 1
                    metadata["hdr_comparisons"].append(comparison)
    metadata["repeat_comparisons"] = {str(count): repeat_comparison(metadata["runs"], count) for count in args.lights}
    metadata["retained_project_copies"] = clean_project_copies(project_copies)
    metadata["failures"] = failures
    save_json(output / "summary.json", metadata)
    print("Results: {}".format(output / "summary.json"), flush=True)
    return int(failures > 0)


if __name__ == "__main__":
    sys.exit(main())
