#!/usr/bin/env python3
"""Run each opaque ownership case in both paths, including equal-depth draw order."""

import argparse
import json
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

from run_benchmark import HERE, PATH_SETTING, clean_project_copies, digest, output_dir, save_json


def run_case(executable, driver, output, mode, case, ssao):
    result = output / (driver + "-" + ("deferred" if mode else "forward"))
    result.mkdir()
    project = Path(tempfile.mkdtemp(prefix="project-", dir=result))
    try:
        for name in ("benchmark.gd", "mixed_fixture.gd", f"{case}_fixture.tscn", "project.godot"):
            shutil.copyfile(HERE / name, project / name)
        if case == "repeat":
            shutil.copyfile(HERE / "repeat_fixture.gd", project / "repeat_fixture.gd")
        config = project / "project.godot"
        source = config.read_text(encoding="utf-8")
        if source.count(PATH_SETTING + "=0") != 1:
            raise ValueError("Missing opaque_shading setting in benchmark project")
        config.write_text(source.replace(PATH_SETTING + "=0", f"{PATH_SETTING}={mode}"), encoding="utf-8")
        env = dict(os.environ)
        env["DEFERRED_BENCHMARK_OUTPUT"] = str(result)
        env["MIXED_FORWARD_REFERENCE"] = str(output / (driver + "-forward"))
        env["MIXED_SSAO"] = str(int(ssao))
        args = [
            str(executable),
            "--path",
            str(project),
            "--rendering-method",
            "forward_plus",
            "--rendering-driver",
            driver,
            "--verbose",
            "--disable-render-loop",
            "--gpu-profile",
            "--max-fps",
            "0",
            "--disable-vsync",
            "--audio-driver",
            "Dummy",
            "--resolution",
            "320x180",
            "--log-file",
            str(result / "engine.log"),
            f"res://{case}_fixture.tscn",
        ]
        startup = None
        if os.name == "nt":
            startup = subprocess.STARTUPINFO()
            startup.dwFlags |= subprocess.STARTF_USESHOWWINDOW
        with (result / "process.log").open("wb") as log:
            proc = subprocess.run(args, env=env, stdout=log, stderr=subprocess.STDOUT, startupinfo=startup, timeout=300)
        if proc.returncode or not (result / f"{case}.json").is_file():
            raise RuntimeError(f"Engine exited with {proc.returncode}. See {result / 'engine.log'}")
        report = json.loads((result / f"{case}.json").read_text(encoding="utf-8"))
        if not report["ok"] or report["driver"] != driver or int(report["requested"]) != mode or report["ssao"] != ssao:
            raise RuntimeError(f"Opaque ownership check failed in {result}")
        return report
    finally:
        pending = clean_project_copies([(result, project)])
        if pending:
            save_json(result / "cleanup.json", pending)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exe", type=Path, required=True)
    parser.add_argument("--driver", choices=("vulkan", "d3d12", "both"), default="both")
    parser.add_argument("--case", choices=("mixed", "repeat"), default="mixed")
    parser.add_argument("--ssao", action="store_true", help="enable SSAO for both opaque paths")
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    executable = args.exe.resolve(strict=True)
    output = output_dir(args.output)
    reports = {}
    for driver in ("vulkan", "d3d12") if args.driver == "both" else (args.driver,):
        reports[driver] = [run_case(executable, driver, output, mode, args.case, args.ssao) for mode in (0, 1)]
    save_json(
        output / "summary.json",
        {"binary": str(executable), "sha256": digest(executable), "ssao": args.ssao, "drivers": reports},
    )
    print(output)


if __name__ == "__main__":
    main()
