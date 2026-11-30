"""Benchmark the playable Gilded March project with the tested GPUScene editor."""

import argparse
import collections
import datetime
import hashlib
import json
import os
import re
import shutil
import subprocess
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
MODES = {"off": (False, False), "batch": (True, False), "cull": (False, True), "both": (True, True)}
VIEWS = ["south", "overview", "crossing", "keep", "walk"]
ORDERS = [
    ("off", "batch", "both", "cull"),
    ("batch", "cull", "off", "both"),
    ("cull", "both", "batch", "off"),
    ("both", "off", "cull", "batch"),
]
VERIFY = re.compile(r"GPUScene verify: runs=(\d+) batches=(\d+) candidates=(\d+) visible=(\d+) draws=(\d+)")


def digest(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def setup(args):
    if args.stage.exists():
        raise ValueError(f"Use a new isolated stage directory: {args.stage}")
    if not (args.project / "March.tscn").is_file() or (args.project / "override.cfg").exists():
        raise ValueError("Expected Gilded March source without a pre-existing override.cfg")
    shutil.copytree(args.project, args.stage)
    args.output.mkdir(parents=True, exist_ok=True)
    source_files = sorted(
        p for p in args.project.rglob("*") if p.is_file() and ".godot" not in p.parts[len(args.project.parts) :]
    )
    files = {p.relative_to(args.project).as_posix(): digest(p) for p in source_files}
    manifest = {
        "source": str(args.project),
        "stage": str(args.stage),
        "binary": str(args.binary),
        "binary_sha256": digest(args.binary),
        "source_files_sha256": files,
        "copied_import_cache": (args.stage / ".godot" / "imported").is_dir(),
        "sampling": {
            "size": [1440, 810],
            "startup_frames": 60,
            "settle_per_view": 45,
            "timed_frames_per_view": 120,
            "audit_frames_per_view": 24,
            "orders": ORDERS,
        },
    }
    (args.output / "manifest.json").write_text(json.dumps(manifest, indent=2, ensure_ascii=False), encoding="utf-8")


def verify_inputs(args, manifest):
    for name, expected in manifest["source_files_sha256"].items():
        if digest(args.project / name) != expected or digest(args.stage / name) != expected:
            raise ValueError(f"Demo source changed: {name}")
    imported = Path(".godot/imported")
    expected_files = {
        p.relative_to(args.project / imported) for p in (args.project / imported).rglob("*") if p.is_file()
    }
    actual_files = {p.relative_to(args.stage / imported) for p in (args.stage / imported).rglob("*") if p.is_file()}
    if not expected_files or expected_files != actual_files:
        raise ValueError("The imported resource set differs from the playable source")
    cache = {}
    for path in sorted(expected_files):
        signature = digest(args.project / imported / path)
        if digest(args.stage / imported / path) != signature:
            raise ValueError(f"Imported runtime resource differs: {path}")
        cache[path.as_posix()] = signature
    manifest["verified_original_and_trial_imports_sha256"] = cache
    manifest["verified_source_after_runs"] = True
    manifest["trial_scripts_sha256"] = {name: digest(HERE / name) for name in ("probe.gd", "run.py", "summarize.py")}
    (args.output / "manifest.json").write_text(json.dumps(manifest, indent=2, ensure_ascii=False), encoding="utf-8")


def capture(args, driver, profile, mode, repeat, audit):
    stem = f"{driver}-{profile}-{mode}-" + ("audit" if audit else f"r{repeat + 1}")
    report_path = args.output / (stem + ".json")
    log_path = report_path.with_suffix(".log")
    batching, culling = MODES[mode]
    settings = f"""[application]
config/use_custom_user_dir=true
config/custom_user_dir_name="gpu-scene-gilded-march-benchmark"
[rendering]
renderer/forward_plus/gpu_scene_batching={str(batching).lower()}
renderer/forward_plus/gpu_scene_culling={str(culling).lower()}
"""
    if profile == "spatial":
        settings += "scaling_3d/mode=0\n"
    (args.stage / "override.cfg").write_text(settings, encoding="utf-8")
    env = os.environ.copy()
    for key in ("MARCH_CAPTURE", "GODOT_GPU_SCENE_CPU_REFERENCE", "GODOT_GPU_SCENE_VERIFY", "MARCH_TRIAL_IMAGES"):
        env.pop(key, None)
    env["MARCH_TRIAL_REPORT"] = str(report_path)
    if audit:
        env["GODOT_GPU_SCENE_VERIFY"] = "1"
        if driver == "vulkan" and mode in ("off", "both"):
            env["MARCH_TRIAL_IMAGES"] = "1"
    command = [
        str(args.binary),
        "--path",
        str(args.stage),
        "--windowed",
        "--resolution",
        "1440x810",
        "--disable-vsync",
        "--max-fps",
        "0",
        "--audio-driver",
        "Dummy",
        "--script",
        str(HERE / "probe.gd"),
    ]
    if driver != "auto":
        command.extend(["--rendering-driver", driver])
    if report_path.exists():
        raise ValueError(f"Refusing to mix an existing measurement with a new run: {report_path}")
    start = datetime.datetime.now(datetime.timezone.utc).isoformat()
    t0 = time.monotonic()
    print("START", stem, flush=True)
    with log_path.open("wb") as log:
        subprocess.run(command, stdout=log, stderr=subprocess.STDOUT, env=env, check=True, timeout=240)
    report = json.loads(report_path.read_text(encoding="utf-8"))
    output = log_path.read_text(encoding="utf-8", errors="replace")
    errors = re.findall(r"(?m)^(?:SCRIPT )?ERROR:.*", output)
    if errors or "MARCH_DONE" not in output:
        raise ValueError(f"{stem} did not complete cleanly: {errors[:4]}")
    if (
        report["renderer"] != "forward_plus"
        or report["scene"] != "res://March.tscn"
        or report["regions"] != 16
        or (driver != "auto" and report["driver"] != driver)
        or [report["width"], report["height"], report["vsync"]] != [1440, 810, 0]
        or abs(report["scale"] - 2 / 3) > 0.001
        or report["scaling_mode"] != (8 if profile == "default" else 0)
        or (report["batching"], report["culling"]) != MODES[mode]
    ):
        raise ValueError(f"Unexpected settings in {report_path}")
    for view in VIEWS:
        rows = report["views"][view]
        if len(rows) != (24 if audit else 120) or any(any(v <= 0 for v in row[:4]) for row in rows):
            raise ValueError(f"Missing frames or invalid timing: {stem}/{view}")
    if not audit and VERIFY.search(output):
        raise ValueError("Diagnostic readback enabled during timing")
    if audit:
        route = {}
        for view in VIEWS:
            window = output.split("MARCH_BEGIN " + view, 1)[1].split("MARCH_END " + view, 1)[0]
            frequencies = collections.Counter(VERIFY.findall(window))
            route[view] = [
                {
                    "frames": n,
                    "runs": int(a),
                    "batches": int(b),
                    "candidates": int(c),
                    "visible": int(v),
                    "draws": int(d),
                }
                for (a, b, c, v, d), n in frequencies.most_common()
            ]
        report["route"] = route
        if mode == "off" and VERIFY.search(output):
            raise ValueError("Off emitted GPUScene draw events")
    report.update({
        "profile": profile,
        "mode": mode,
        "repeat": repeat + 1,
        "process_start_utc": start,
        "process_seconds": round(time.monotonic() - t0, 3),
        "command": command,
    })
    report_path.write_text(json.dumps(report, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    print(
        "DONE",
        stem,
        report["driver"],
        report["upscaling"].get("implementation"),
        report.get("route", {}).get("overview", [])[:1],
        report["process_seconds"],
        flush=True,
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("setup", "audit", "time", "verify"))
    parser.add_argument("--project", type=Path, required=True)
    parser.add_argument("--stage", type=Path, required=True)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--drivers", nargs="+", default=["vulkan", "d3d12"], choices=("auto", "vulkan", "d3d12"))
    parser.add_argument("--profiles", nargs="+", default=["default", "spatial"], choices=("default", "spatial"))
    parser.add_argument("--modes", nargs="+", default=list(MODES), choices=MODES)
    parser.add_argument("--rounds", nargs="+", type=int, default=[1, 2, 3, 4], choices=(1, 2, 3, 4))
    args = parser.parse_args()
    for key in ("project", "stage", "binary", "output"):
        setattr(args, key, getattr(args, key).resolve())
    if args.action == "setup":
        setup(args)
        return
    manifest = json.loads((args.output / "manifest.json").read_text(encoding="utf-8"))
    if str(args.stage) != manifest["stage"] or digest(args.binary) != manifest["binary_sha256"]:
        raise ValueError("Stage or candidate does not match the measurement manifest")
    if args.action == "verify":
        verify_inputs(args, manifest)
        return
    for index in [0] if args.action == "audit" else [r - 1 for r in args.rounds]:
        for driver in args.drivers if index % 2 == 0 else reversed(args.drivers):
            for profile in args.profiles if index % 2 == 0 else reversed(args.profiles):
                order = (
                    ORDERS[index] if profile == "spatial" else (("off", "both") if index % 2 == 0 else ("both", "off"))
                )
                for mode in order:
                    if mode in args.modes:
                        capture(args, driver, profile, mode, index, args.action == "audit")


if __name__ == "__main__":
    main()
