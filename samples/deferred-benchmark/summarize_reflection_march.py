"""Aggregate final Gilded March reflection timing and preserve raw frame samples."""

import argparse
import json
import statistics
import zipfile
from pathlib import Path

from summarize_ssao_march import DRIVERS, METRICS, QUANTILES, VIEWS, compare, frame_stats, require


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    groups = {}
    profiles = {}
    archive_path = args.output / "march-performance-frames.zip"
    with zipfile.ZipFile(archive_path.with_suffix(".tmp"), "w", zipfile.ZIP_DEFLATED) as archive:
        for profile in ("original", "taa"):
            base = args.root / f"march-reflection-timing-{profile}"
            path = base / "summary.json"
            if not path.exists():
                continue
            summary = json.loads(path.read_text(encoding="utf8"))
            if len(summary["runs"]) < 16:
                continue
            require(
                summary["profile"] == profile
                and summary["reflections"] == "both"
                and summary["warmup"] == 90
                and summary["frames"] == 120
                and not summary["capture"]
                and not summary["cpu_phases"],
                str(path),
            )
            archive.write(path, f"{profile}/summary.json")
            profiles[profile] = {k: summary[k] for k in ("binary_sha256", "project_sha256", "scene_sha256")}
            stats = {}
            for run in summary["runs"]:
                name = run["run"]
                driver, route, index = name.split("-")
                trial_path = base / name / "trial.json"
                trial = json.loads(trial_path.read_text(encoding="utf8"))
                archive.write(trial_path, f"{profile}/{name}/trial.json")
                expected = "NVIDIA DLSS SR" if profile == "original" else "Native"
                require(
                    trial["upscaling"]["implementation"] == expected
                    and not trial["upscaling"]["fallback_reason"]
                    and trial["regions"] == 16
                    and not trial["hidden"]
                    and not trial["captures"],
                    name,
                )
                reflections = run["reflections"]
                require(
                    reflections["requested"] == "both"
                    and reflections["ssr_environment_enabled"]
                    and len(reflections["local_probe_configuration"]) == 3,
                    name,
                )
                lines = (trial_path.parent / "engine.log").read_text(encoding="utf8", errors="replace").splitlines()
                transitions = [line for line in lines if line.startswith("Deferred opaque viewport ")]
                require(any("MARCH_DEFERRED_DONE" in line for line in lines), name)
                if route == "deferred":
                    require(transitions and transitions[-1].endswith(": Deferred"), name)
                samples = {camera: trial["views"][camera]["samples"] for camera in VIEWS}
                require(all(len(rows) == 120 for rows in samples.values()), name)
                samples["all_five"] = [row for cam in VIEWS for row in samples[cam]]
                stats[driver, route, int(index)] = {cam: frame_stats(rows) for cam, rows in samples.items()}
                profiles[profile].setdefault("runs", {})[name] = {
                    "upscaling": trial["upscaling"],
                    "device": trial["device"],
                    "route_transitions": transitions,
                    "reflections": reflections,
                }
            for driver in DRIVERS:
                group = groups[f"{profile}/{driver}"] = {}
                for camera in ("all_five", *VIEWS):
                    bucket = group[camera] = {}
                    for metric in METRICS:
                        for q in QUANTILES:
                            values = {
                                route: [stats[driver, route, i][camera][metric][q] for i in range(1, 5)]
                                for route in ("deferred", "forward")
                            }
                            entry = bucket[f"{metric}_{q}"] = compare(values["deferred"], values["forward"])
                            for route, series in values.items():
                                entry[route] = {
                                    "median_ms": statistics.median(series),
                                    "same_path_span_ms": max(series) - min(series),
                                    "rounds_ms": series,
                                }
    archive_path.with_suffix(".tmp").replace(archive_path)
    out = args.output / "march-performance.json"
    out.with_suffix(".tmp").write_text(
        json.dumps(
            {
                "profiles": profiles,
                "groups": groups,
                "method": "Positive deltas are Deferred minus Forward+. Each process warms up 90 frames and samples 120 per camera. Clean timings omit GPU marker profiling and HDR readback. Zero marker counts in these processes provide no evidence about hits or probes. Four paired process rounds. The all_five quantiles pool equal camera sample counts within each round.",
            },
            indent=2,
        ),
        encoding="utf8",
    )
    out.with_suffix(".tmp").replace(out)


if __name__ == "__main__":
    main()
