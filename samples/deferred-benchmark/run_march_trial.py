"""Compare Godot's opaque paths on a private copy of the original Gilded March project."""

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent


def percentile(values, p):
    ordered = sorted(values)
    idx = (len(ordered) - 1) * p
    lo = int(idx)
    return round(ordered[lo] + (ordered[min(lo + 1, len(ordered) - 1)] - ordered[lo]) * (idx - lo), 4)


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def reflection_evidence(args, result, folder):
    if not args.reflections:
        return None
    report = result.get("reflections", {})
    want_ssr = args.reflections in ("ssr", "both")
    want_probes = args.reflections in ("probes", "both")
    if (
        report.get("requested") != args.reflections
        or report.get("ssr_environment_enabled") != want_ssr
        or bool(report.get("local_probe_configuration")) != want_probes
    ):
        raise RuntimeError(f"Unexpected reflection configuration in {folder}: {report}")
    frames = list(report["observed_frames"].values())
    markers = [frame["main_view_markers"] for frame in frames]
    captures = [marker for frame in frames for marker in frame["probe_capture_markers"]]
    controls = report["probe_controls"]
    if any("error" in control for control in controls.values()):
        raise RuntimeError(f"Probe HDR control failed in {folder}: {controls}")
    ready = sum("SSR Result Ready" in sample for sample in markers)
    if (args.capture or args.cpu_phases) and bool(ready) != want_ssr:
        raise RuntimeError(f"{folder}: expected SSR readiness {want_ssr}, observed {ready} ready frames")
    return {
        "requested": report["requested"],
        "ssr_environment_enabled": report["ssr_environment_enabled"],
        "ssr_ready_frames": ready,
        "ssr_warmup_frames": sum("SSR History Warmup" in sample for sample in markers),
        "ssr_unavailable_frames": sum("SSR Input Unavailable" in sample for sample in markers),
        "local_probe_configuration": report["local_probe_configuration"],
        "forward_probe_capture_markers": captures.count("Forward Reflection Probe Capture"),
        "probe_filter_step_markers": sum(
            marker.startswith("Post-Process ReflectionProbe, Step ") for marker in captures
        ),
        "probe_consumer_observed_in_hdr": any(control["probe_effect_samples"] > 0 for control in controls.values())
        if controls
        else None,
        "probe_controls": controls,
    }


def run(args, stage, driver, mode, index):
    folder = args.output / f"{driver}-{mode}-{index + 1}"
    folder.mkdir()
    settings = (
        '[application]\nconfig/use_custom_user_dir=true\nconfig/custom_user_dir_name="deferred-march-benchmark"\n'
    )
    settings += f"[rendering]\nrenderer/forward_plus/opaque_shading={int(mode == 'deferred')}\n"
    if args.profile in ("spatial", "taa"):
        settings += "scaling_3d/mode=0\n"
        if args.profile == "taa":
            settings += "anti_aliasing/quality/use_taa=true\nscaling_3d/scale=1.0\n"
    (stage / "override.cfg").write_text(settings, encoding="utf-8")
    cmd = [
        str(args.exe),
        "--path",
        str(stage),
        "--rendering-driver",
        driver,
        "--rendering-method",
        "forward_plus",
        "--audio-driver",
        "Dummy",
        "--disable-vsync",
        "--max-fps",
        "0",
        "--windowed",
        "--resolution",
        "1440x810",
        "--verbose",
        "--log-file",
        str(folder / "engine.log"),
        "--script",
        "res://deferred_trial/march_trial.gd",
    ]
    if args.capture or args.history_clip:
        cmd.extend(["--fixed-fps", "60"])
    if args.capture or args.cpu_phases or args.history_clip:
        cmd.append("--gpu-profile")
    env = os.environ.copy()
    env.pop("MARCH_CAPTURE", None)
    env.update(
        MARCH_DEFERRED_CAPTURE=str(int(args.capture)),
        MARCH_DEFERRED_SSAO=str(int(args.ssao)),
        MARCH_DEFERRED_REFLECTIONS=args.reflections,
        MARCH_DEFERRED_CPU_PHASES=str(int(args.cpu_phases)),
        MARCH_DEFERRED_OUT=str(folder),
        MARCH_DEFERRED_HIDE=args.hide,
        MARCH_DEFERRED_HISTORY_CLIP=args.history_clip,
        MARCH_DEFERRED_HISTORY_FRAMES=str(args.history_frames),
        MARCH_DEFERRED_FRAMES=str(args.frames),
        MARCH_DEFERRED_WARMUP=str(args.warmup),
    )
    info = subprocess.STARTUPINFO()
    info.dwFlags |= subprocess.STARTF_USESHOWWINDOW
    info.wShowWindow = 0
    print("START", folder.name, flush=True)
    with (folder / "process.log").open("wb") as log:
        subprocess.run(
            cmd, env=env, stdout=log, stderr=subprocess.STDOUT, startupinfo=info, check=True, timeout=args.timeout
        )
    result = json.loads((folder / "trial.json").read_text(encoding="utf-8"))
    log = (folder / "engine.log").read_text(encoding="utf-8", errors="replace")
    lines = log.splitlines()
    errors = []
    for i, line in enumerate(lines):
        if not line.startswith(("ERROR:", "SCRIPT ERROR:")):
            continue
        detail = lines[i + 1] if i + 1 < len(lines) else ""
        if (
            "Loader Message" in line
            and "loader_get_json: Failed to open JSON file" in detail
            and "EOSOverlayVkLayer-Win" in detail
        ):
            continue  # The host has stale optional Epic overlay registrations.
        errors.append(line)
    if "MARCH_DEFERRED_DONE" not in log or errors:
        raise RuntimeError(f"Engine errors in {folder}: {errors[:3]}")
    if (
        result["driver"] != driver
        or result["regions"] != 16
        or result["size"] != [1440, 810]
        or result["requested"] != int(mode == "deferred")
    ):
        raise RuntimeError(f"Unexpected effective configuration: {folder}")
    if args.ssao and not result.get("ssao"):
        raise RuntimeError(f"SSAO was disabled in {folder}")
    reflections = reflection_evidence(args, result, folder)
    if any("error" in capture for capture in result["captures"].values()):
        raise RuntimeError(f"Capture failed: {folder}")
    if args.history_clip:
        clip = result["history_clip"]
        expected_marker = "Deferred Opaque End" if mode == "deferred" else "Forward Opaque"
        if (
            clip.get("frames_after_reveal") != args.history_frames
            or clip.get("covered") != (args.history_clip == "occluded")
            or expected_marker not in clip.get("markers", [])
            or len(list(folder.glob("reveal-*.png"))) != args.history_frames + 1
        ):
            raise RuntimeError(f"Missing history clip or route on {folder}: {clip}")
    provider = result["upscaling"].get("implementation")
    if args.require_upscaler and provider != args.require_upscaler:
        raise RuntimeError(f"{folder}: expected {args.require_upscaler}, got {provider}")
    metrics = {}
    for name, data in result["views"].items():
        rows = data["samples"]
        if args.require_path:
            routes = data["paths"]
            if not routes.get(mode) or routes.get("forward" if mode == "deferred" else "deferred", 0):
                raise RuntimeError(f"{folder}/{name}: requested {mode}, observed {routes}")
        if len(rows) != args.frames or any(row[2] <= 0 for row in rows):
            raise RuntimeError(f"Missing GPU samples: {name}")
        metrics[name] = {
            key: [percentile(column, 0.5), percentile(column, 0.95)]
            for key, column in zip(("wall", "cpu", "gpu"), zip(*rows))
        }
        if args.cpu_phases:
            segments = data.get("phase_samples", [])
            if any(("ssao" in entry["gpu_ms"]) != args.ssao for entry in segments):
                raise RuntimeError(f"Unexpected SSAO marker for {folder}/{name}")
            ids = [entry["gpu_frame"] for entry in segments]
            if not ids or ids != sorted(set(ids)) or not any("opaque_common" in entry["cpu_us"] for entry in segments):
                raise RuntimeError(f"Missing, incomplete, or duplicated viewport stage timing: {folder}/{name}")
            metrics[name]["phase_frames"] = len(ids)
            for unit in ("cpu_us", "gpu_ms"):
                names = sorted({key for entry in segments for key in entry[unit]})
                aggregate = {}
                for key in names:
                    values = [entry[unit][key] for entry in segments if key in entry[unit]]
                    aggregate[key] = {
                        "samples": len(values),
                        "p50": percentile(values, 0.5),
                        "p95": percentile(values, 0.95),
                    }
                metrics[name]["stages_" + unit] = aggregate
    print("DONE", folder.name, result["upscaling"].get("implementation"), flush=True)
    run_summary = {
        "run": folder.name,
        "driver": driver,
        "mode": mode,
        "metrics": metrics,
        "upscaling": result["upscaling"],
        "routes": {k: v["paths"] for k, v in result["views"].items()},
    }
    if reflections is not None:
        run_summary["reflections"] = reflections
    return run_summary


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exe", type=Path, required=True)
    parser.add_argument("--project", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--drivers", nargs="+", choices=["vulkan", "d3d12"], default=["d3d12", "vulkan"])
    parser.add_argument("--modes", nargs="+", choices=["forward", "deferred"], default=["forward", "deferred"])
    parser.add_argument("--profile", choices=["original", "spatial", "taa"], default="original")
    parser.add_argument("--require-upscaler", help="require the actual implementation reported by the viewport")
    parser.add_argument("--ssao", action="store_true", help="enable SSAO on the private trial scene")
    parser.add_argument(
        "--reflections",
        choices=("probes", "ssr", "both"),
        default="",
        help="enable local probes, screen-space reflections, or both in the private scene",
    )
    parser.add_argument(
        "--require-path", action="store_true", help="check observed GPU markers on every audited camera"
    )
    diagnostic = parser.add_mutually_exclusive_group()
    diagnostic.add_argument("--capture", action="store_true")
    diagnostic.add_argument(
        "--history-clip",
        choices=["occluded", "clear"],
        default="",
        help="capture a fixed-step 128x128 crop before and after uncovering a near-field quad",
    )
    parser.add_argument(
        "--history-frames", type=int, default=16, help="number of frames to examine after the quad disappears"
    )
    diagnostic.add_argument(
        "--cpu-phases",
        action="store_true",
        help="per-root-viewport render-thread CPU (us) and matched GPU stages (ms), without pixel readbacks",
    )
    parser.add_argument("--hide", choices=["terrain", "meadow"], default="", help="independent visibility diagnostic")
    parser.add_argument("--rounds", type=int, default=1)
    parser.add_argument("--frames", type=int, default=120)
    parser.add_argument("--warmup", type=int, default=45)
    parser.add_argument("--timeout", type=int, default=240)
    args = parser.parse_args()
    args.exe, args.output, args.project = (p.resolve() for p in (args.exe, args.output, args.project))
    if not (args.project / "March.tscn").is_file() or (args.project / "override.cfg").exists():
        parser.error("Expected the original March project without an override.cfg")
    if args.rounds < 1 or args.frames < 4 or args.warmup < 1:
        parser.error("Use positive rounds and warmup, and at least four frames")
    if args.history_frames < 1:
        parser.error("--history-frames must be positive")
    if args.require_path and not (args.capture or args.cpu_phases):
        parser.error("--require-path needs --capture or --cpu-phases")
    args.output.mkdir(parents=True, exist_ok=False)
    summary = {
        "binary_sha256": sha(args.exe),
        "project_sha256": sha(args.project / "project.godot"),
        "scene_sha256": sha(args.project / "March.tscn"),
        "profile": args.profile,
        "capture": args.capture,
        "cpu_phases": args.cpu_phases,
        "ssao": args.ssao,
        "frames": args.frames,
        "warmup": args.warmup,
        "runs": [],
    }
    if args.reflections:
        summary["reflections"] = args.reflections
    with tempfile.TemporaryDirectory(prefix="deferred-march-", ignore_cleanup_errors=True) as temp:
        stage = Path(temp) / "project"
        shutil.copytree(args.project, stage)
        scripts = stage / "deferred_trial"
        scripts.mkdir()
        for name in ("benchmark.gd", "march_trial.gd"):
            shutil.copyfile(HERE / name, scripts / name)
        for i in range(args.rounds):
            for driver in args.drivers if i % 2 == 0 else list(reversed(args.drivers)):
                for mode in args.modes if i % 2 == 0 else list(reversed(args.modes)):
                    summary["runs"].append(run(args, stage, driver, mode, i))
                    (args.output / "summary.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
    if Path(temp).exists():
        print(f"Windows retained the temporary project directory: {temp}", flush=True)


if __name__ == "__main__":
    main()
