"""Aggregate four paired Gilded March performance rounds without GPU readback or rendering."""

import argparse
import hashlib
import json
import math
import statistics
from pathlib import Path

VIEWS = ("south", "overview", "crossing", "keep", "walk")
DRIVERS = ("d3d12", "vulkan")
METRICS = ("wall", "cpu", "gpu")
QUANTILES = {"p50": 0.5, "p95": 0.95}
ROUNDS = 4


def load(path):
    return json.loads(path.read_text(encoding="utf8"))


def require(condition, message):
    if not condition:
        raise ValueError(message)


def quantile(values, fraction):
    items = sorted(values)
    rank = (len(items) - 1) * fraction
    lo = math.floor(rank)
    hi = math.ceil(rank)
    return items[lo] + (items[hi] - items[lo]) * (rank - lo)


def frame_stats(rows):
    return {
        name: {
            quantile_name: quantile([row[i] for row in rows], fraction) for quantile_name, fraction in QUANTILES.items()
        }
        for i, name in enumerate(METRICS)
    }


def runtime(trial, folder):
    info = trial["upscaling"]
    require(trial["regions"] == 16 and trial["size"] == [1440, 810] and not trial["hidden"], str(folder))
    require(info["implementation"] == "NVIDIA DLSS SR" and not info.get("fallback_reason"), str(folder))
    require(info["input_size"] == "(960, 540)" and info["output_size"] == "(1440, 810)", str(folder))
    return {k: trial[k] for k in ("device", "scale", "size", "regions", "upscaling")}


def per_trial(folder, route, enabled, nframes):
    trial_file = folder / "trial.json"
    trial = load(trial_file)
    driver, mode, _ = folder.name.split("-")
    require((driver, mode) == (trial["driver"], route), str(folder))
    require(trial["requested"] == int(route == "deferred") and trial["ssao"] == enabled, str(folder))
    require(not trial["captures"] and set(trial["views"]) == set(VIEWS), str(folder))
    effective = runtime(trial, folder)
    samples = {}
    phase_report = {}
    for camera, view in trial["views"].items():
        rows = view["samples"]
        require(
            len(rows) == nframes
            and all(len(row) == 3 and all(math.isfinite(v) and v > 0 for v in row) for row in rows),
            f"Sample counts/units: {folder}/{camera}",
        )
        samples[camera] = rows
        phases = view.get("phase_samples", [])
        if phases:
            ids = [entry["gpu_frame"] for entry in phases]
            require(ids == sorted(set(ids)) and all(entry["route"] == route for entry in phases), str(folder))
            require(all(("ssao" in entry["gpu_ms"]) == enabled for entry in phases), str(folder))
            require(view["paths"] == {route: len(ids)}, str(folder))
            phase_report[camera] = {
                "frames": len(ids),
                "route": route,
                "first_gpu_frame": min(ids),
                "last_gpu_frame": max(ids),
            }
            for unit in ("cpu_us", "gpu_ms"):
                labels = sorted(set().union(*(entry[unit] for entry in phases)))
                stage = {}
                for label in labels:
                    vals = [e[unit][label] for e in phases if label in e[unit]]
                    stage[label] = {
                        "n": len(vals),
                        "p50": round(quantile(vals, 0.5), 6),
                        "p95": round(quantile(vals, 0.95), 6),
                    }
                phase_report[camera][unit] = stage
    samples["all_five"] = [row for camera in VIEWS for row in samples[camera]]
    lines = (folder / "engine.log").read_text(encoding="utf8", errors="replace").splitlines()
    transitions = [line.split(": ", 1)[-1] for line in lines if line.startswith("Deferred opaque viewport ")]
    require(any("MARCH_DEFERRED_DONE" in line for line in lines), str(folder))
    evidence = {"path_transitions": transitions, "trial_sha256": hashlib.sha256(trial_file.read_bytes()).hexdigest()}
    return {name: frame_stats(rows) for name, rows in samples.items()}, effective, phase_report, evidence


def compare(left, right):
    deltas = [a - b for a, b in zip(left, right)]
    noise = max(max(left) - min(left), max(right) - min(right))
    mid = statistics.median(deltas)
    verdict = "within_observed_range"
    if abs(mid) > noise:
        if all(x > 0 for x in deltas):
            verdict = "slower_beyond_observed_range"
        elif all(x < 0 for x in deltas):
            verdict = "faster_beyond_observed_range"
        else:
            verdict = "mixed_rounds"
    return {
        "round_delta_ms": [round(x, 6) for x in deltas],
        "median_paired_delta_ms": round(mid, 6),
        "delta_of_medians_ms": round(statistics.median(left) - statistics.median(right), 6),
        "max_same_path_span_ms": round(noise, 6),
        "assessment": verdict,
    }


def collect(root):
    inputs = {}
    runs = {}
    references = {}
    timing_sources = {}
    settings = {}
    for enabled in (True, False):
        name = "march-timing-" + ("on" if enabled else "off")
        folder = root / name
        summary = load(folder / "summary.json")
        require(summary["ssao"] == enabled and not summary["cpu_phases"] and not summary["capture"], name)
        require(summary["profile"] == "original" and summary["frames"] == 120 and summary["warmup"] == 90, name)
        require(len(summary["runs"]) == len(DRIVERS) * 2 * ROUNDS, "Incomplete rounds: " + name)
        identity = {k: summary[k] for k in ("binary_sha256", "project_sha256", "scene_sha256")}
        if references:
            require(references == identity, "Timing source hashes changed")
        references = identity
        for item in summary["runs"]:
            driver, mode = item["driver"], item["mode"]
            group = ("D" if mode == "deferred" else "F") + str(int(enabled))
            index = int(item["run"].rsplit("-", 1)[1])
            source = folder / item["run"]
            stats, effective, phases, evidence = per_trial(source, mode, enabled, summary["frames"])
            require(not phases, f"Instrumentation in primary timing: {source}")
            settings.setdefault(driver, effective)
            require(effective == settings[driver], str(source))
            key = (driver, group, index)
            require(key not in runs, "Duplicate round: " + str(key))
            runs[key] = stats
            timing_sources[f"{name}/{item['run']}"] = evidence
        inputs[name] = [item["run"] for item in summary["runs"]]
    return references, inputs, settings, runs, timing_sources


def summarize_groups(runs):
    results = {}
    tails = []
    for driver in DRIVERS:
        backend = results[driver] = {}
        for view in ("all_five",) + VIEWS:
            stats = backend[view] = {}
            for metric in METRICS:
                stats[metric] = {}
                for percentile in QUANTILES:
                    series = {
                        label: [runs[driver, label, idx][view][metric][percentile] for idx in range(1, ROUNDS + 1)]
                        for label in ("F0", "F1", "D0", "D1")
                    }
                    item = stats[metric][percentile] = {}
                    for label, vals in series.items():
                        item[label] = {
                            "round_ms": [round(v, 6) for v in vals],
                            "median_ms": round(statistics.median(vals), 6),
                            "same_path_span_ms": round(max(vals) - min(vals), 6),
                        }
                    for left, right in (("D1", "F1"), ("D0", "F0"), ("D1", "D0"), ("F1", "F0")):
                        item[f"{left}_minus_{right}"] = compare(series[left], series[right])
                    incremental = [
                        d1 - d0 - (f1 - f0)
                        for d1, d0, f1, f0 in zip(series["D1"], series["D0"], series["F1"], series["F0"])
                    ]
                    item["ssao_cost_difference_ms"] = round(statistics.median(incremental), 6)
                    primary = item["D1_minus_F1"]
                    if percentile == "p95" and metric in ("wall", "gpu") and primary["assessment"].startswith("slower"):
                        tails.append({"driver": driver, "view": view, "metric": metric, **primary})
    return results, tails


def diagnostics(root, identity):
    visits = {}
    for driver in DRIVERS:
        folder = root / f"diagnostic-{driver}"
        summary = load(folder / "summary.json")
        require(summary["cpu_phases"] and summary["ssao"] and not summary["capture"], str(folder))
        require(all(summary[k] == v for k, v in identity.items()), str(folder))
        require(len(summary["runs"]) == 2, str(folder))
        visits[driver] = {}
        for item in summary["runs"]:
            _, _, phase, evidence = per_trial(folder / item["run"], item["mode"], True, summary["frames"])
            require(set(phase) == set(VIEWS), str(folder))
            visits[driver][item["mode"]] = {"views": phase, **evidence}
    return visits


def historic_reference(path, current, identity):
    previous = load(path / "original-performance.json")
    manifest = load(path / "manifest.json")
    match = all(manifest[k] == identity[k] for k in ("project_sha256", "scene_sha256"))
    reference = {
        "binary_sha256": manifest["editor_sha256"],
        "project_scene_hash_match": match,
        "source": "issue2251-deferred-gilded-march/original-performance.json",
        "by_driver": {},
    }
    if not match:
        return reference
    for driver in DRIVERS:
        by_view = reference["by_driver"][driver] = {}
        for name in VIEWS:
            cell = by_view[name] = {}
            for metric in METRICS:
                prior = previous[driver][name]["deferred"]
                now = current[driver][name][metric]
                cell[metric] = {
                    "v31_d0_ms": prior[metric],
                    "current_d0_minus_v31_ms": [
                        round(now[q]["D0"]["median_ms"] - old, 6) for q, old in zip(QUANTILES, prior[metric])
                    ],
                    "v31_d0_p95_round_ms": prior[metric + "_p95_runs"],
                    "v31_f0_p95_ms": previous[driver][name]["forward"][metric][1],
                    "current_f0_minus_v31_p95_ms": round(
                        now["p95"]["F0"]["median_ms"] - previous[driver][name]["forward"][metric][1], 6
                    ),
                }
    return reference


def same_scene_reference(root, identity, current, historical):
    folder = root / "march-v31-off"
    summary_file = folder / "summary.json"
    if not summary_file.exists():
        return {"status": "pending", "source": folder.name}
    summary = load(summary_file)
    if len(summary["runs"]) < len(DRIVERS) * 2 * ROUNDS:
        return {"status": "pending", "completed_runs": len(summary["runs"]), "source": folder.name}
    require(summary["binary_sha256"] == historical["editor_sha256"], "v3.1 executable mismatch")
    require(all(summary[k] == identity[k] for k in ("project_sha256", "scene_sha256")), "v3.1 scene mismatch")
    require(not summary["ssao"] and not summary["cpu_phases"] and not summary["capture"], str(folder))
    require(summary["frames"] == 120 and summary["warmup"] == 90 and summary["profile"] == "original", str(folder))
    raw = {}
    evidence = {}
    for run in summary["runs"]:
        source = folder / run["run"]
        index = int(run["run"].rsplit("-", 1)[-1])
        stats, _, _, proof = per_trial(source, run["mode"], False, summary["frames"])
        mode = "D0" if run["mode"] == "deferred" else "F0"
        key = (run["driver"], mode, index)
        require(key not in raw, str(source))
        raw[key] = stats
        evidence[run["run"]] = proof
    groups = {}
    tails = []
    for driver in DRIVERS:
        backend = groups[driver] = {}
        for view in ("all_five",) + VIEWS:
            camera = backend[view] = {}
            for metric in METRICS:
                camera[metric] = {}
                for q in QUANTILES:
                    cell = camera[metric][q] = {}
                    for mode in ("F0", "D0"):
                        old = [raw[driver, mode, i][view][metric][q] for i in range(1, ROUNDS + 1)]
                        final = current[driver][view][metric][q][mode]["round_ms"]
                        change = compare(final, old)
                        cell[mode] = {
                            "v31_median_ms": round(statistics.median(old), 6),
                            "v31_round_ms": [round(x, 6) for x in old],
                            **change,
                        }
                        if (
                            change["assessment"].startswith("slower")
                            and mode == "D0"
                            and q == "p95"
                            and metric in ("gpu", "wall")
                        ):
                            tails.append({"driver": driver, "view": view, "metric": metric, **change})
                    cell["change_in_deferred_minus_forward_ms"] = round(
                        cell["D0"]["delta_of_medians_ms"] - cell["F0"]["delta_of_medians_ms"], 6
                    )
    return {
        "status": "complete",
        "source": folder.name,
        "v31_binary_sha256": summary["binary_sha256"],
        "project_and_scene_sha256_match": True,
        "order": [r["run"] for r in summary["runs"]],
        "method": "Candidate and v3.1 are separate batches on identical scene files; round index pairs are ordinal. F0 and change-in-D0-minus-F0 expose common shifts.",
        "source_runs": evidence,
        "current_minus_v31": groups,
        "slower_d0_tails": tails,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path, help="Directory containing march-timing-{off,on} and diagnostic-{driver}")
    parser.add_argument("output", type=Path)
    parser.add_argument(
        "--v31",
        type=Path,
        default=Path(__file__).resolve().parents[2] / "data-collection" / "issue2251-deferred-gilded-march",
    )
    args = parser.parse_args()
    identity, order, effective, runs, sources = collect(args.root)
    summary, tails = summarize_groups(runs)
    report = {
        **identity,
        "effective_runtime": effective,
        "method": {
            "units": "milliseconds; diagnostic CPU stages use microseconds",
            "measurement": "wall = process_frame interval; cpu = measured viewport CPU plus frame setup; gpu = measured viewport GPU",
            "population": "Each camera has 120 samples after 90 warmup frames; all_five concatenates equal samples from each camera (600 per round).",
            "estimator": "Per-round linearly interpolated quantiles, then median of four rounds. Deltas use paired round indices.",
            "noise": "Largest within-cell four-round max minus min. A reproducible regression requires all four paired deltas positive and their median greater than that span. This is descriptive and provides no confidence interval.",
            "secondary_deltas": "On and off were separate batches. Round indices are paired by ordinal; cross-batch cost differences may include host drift.",
            "route": "Timing has GPU profiling and readbacks disabled; engine logs report Deferred path transitions. Separate same-hash 24-frame route/phase audits run with GPU profiling. Stage intervals overlap.",
            "baseline": "v3.1 is historical and unpaired; cross-build deltas can reflect host load. F0 movement is shown alongside D0.",
        },
        "execution_order": order,
        "source_runs": sources,
        "camera_and_equal_weight_five_camera_metrics": summary,
        "repeatable_slower_ssao_on_tails": tails,
        "separate_phase_audits": diagnostics(args.root, identity),
        "historical_off": historic_reference(args.v31, summary, identity),
    }
    report["same_scene_v31_off"] = same_scene_reference(args.root, identity, summary, load(args.v31 / "manifest.json"))
    args.output.write_text(json.dumps(report, indent=2, allow_nan=False) + "\n", encoding="utf8")


if __name__ == "__main__":
    main()
