"""Summarize SSAO four-way captures and preserve gaps in the available evidence."""

import argparse
import json
import zipfile
from pathlib import Path

import numpy as np
from compare_march_trials import pair_images

BENCHMARK_CASES = (
    "terrain-native",
    "terrain-raw",
    "quality-verylow",
    "quality-ultra",
    "sky-omni",
    "sky-full",
    "glass-ssao",
)
BACKENDS = ("d3d12", "vulkan")


def load(path):
    return json.loads(path.read_text(encoding="utf-8"))


def hdr(path, width, height):
    pixels = np.fromfile(path, dtype="<f4").reshape(height, width, 4)
    if not np.isfinite(pixels).all():
        raise ValueError(f"Nonfinite linearly encoded HDR: {path}")
    return pixels


def interior(forward_off):
    # March does not capture prepass depth/normal. Follow the existing March
    # comparison's Forward+-only color edge heuristic and exclude image borders.
    rgb = forward_off[..., :3]
    magnitude = np.max(np.abs(rgb), axis=-1)
    edges = np.zeros(rgb.shape[:2], dtype=bool)
    for axis in (0, 1):
        change = np.max(np.abs(rgb - np.roll(rgb, 1, axis=axis)), axis=-1) > np.maximum(magnitude * 0.08, 0.015)
        edges |= change | np.roll(change, -1, axis=axis)
    edges[[0, -1], :] = True
    edges[:, [0, -1]] = True
    return ~edges


def p95(values):
    return float(np.quantile(values, 0.95)) if values.size else None


def report_delta(forward_delta, deferred_delta, threshold, mask):
    f = forward_delta[..., :3][mask]
    d = deferred_delta[..., :3][mask]
    f_mag = np.max(np.abs(f), axis=-1)
    d_mag = np.max(np.abs(d), axis=-1)
    f_effect = f_mag > threshold
    d_effect = d_mag > threshold
    union = int(np.count_nonzero(f_effect | d_effect))
    # Keep signs in the underlying subtraction; a sign reversal contributes
    # twice the effect rather than canceling upon taking magnitudes.
    error = np.max(np.abs(d - f), axis=-1)
    return {
        "pixels": int(f_mag.size),
        "forward_effect_pixels": int(np.count_nonzero(f_effect)),
        "deferred_effect_pixels": int(np.count_nonzero(d_effect)),
        "effect_iou": np.count_nonzero(f_effect & d_effect) / union if union else None,
        "forward_effect_abs_p95": p95(f_mag[f_effect]),
        "deferred_effect_abs_p95": p95(d_mag[d_effect]),
        "linear_rgb_difference_abs_p95": p95(error),
        "active_linear_rgb_difference_abs_p95": p95(error[f_effect]),
        "active_relative_error_p95": p95(error[f_effect] / np.maximum(f_mag[f_effect], threshold)),
        "forward_active_signed_rgb_mean": f[f_effect].mean(axis=0).tolist() if f_effect.any() else None,
        "deferred_active_signed_rgb_mean": d[d_effect].mean(axis=0).tolist() if d_effect.any() else None,
    }


def capture_delta(cells, threshold):
    f0, d0, f1, d1 = cells
    return report_delta(f1 - f0, d1 - d0, threshold, interior(f0))


def matching(items, fields):
    for field in fields:
        if any(item[field] != items[0][field] for item in items[1:]):
            raise ValueError(f"Four-way inputs differ in {field}")


def march(root, profile, threshold):
    trials = [root / f"march-capture-{profile}-{state}" for state in ("off", "on")]
    if any(not (trial / "summary.json").exists() for trial in trials):
        return {"missing": [str(trial) for trial in trials if not (trial / "summary.json").exists()]}
    summaries = [load(trial / "summary.json") for trial in trials]
    matching(summaries, ["binary_sha256", "project_sha256", "scene_sha256", "profile", "frames", "warmup"])
    if [item["ssao"] for item in summaries] != [False, True] or not all(item["capture"] for item in summaries):
        raise ValueError("Unexpected March capture configuration")
    results = {}
    outstanding = {}
    for driver in sorted({run["driver"] for summary in summaries for run in summary["runs"]}):
        cells = [
            [trial / run["run"] for run in summary["runs"] if run["driver"] == driver and run["mode"] == mode]
            for trial, summary in zip(trials, summaries)
            for mode in ("forward", "deferred")
        ]
        results[driver] = [march_round(folders, threshold) for folders in zip(*cells)]
        counts = [len(cell) for cell in cells]
        if len(set(counts)) != 1:
            outstanding[driver] = counts
    return {
        "binary_sha256": summaries[0]["binary_sha256"],
        "backends": results,
        "unpaired_round_counts_f0_d0_f1_d1": outstanding,
    }


def march_round(folders, threshold):
    trials = [load(folder / "trial.json") for folder in folders]
    matching(trials, ["upscaling"])
    captures = {}
    for name, deferred_on in trials[3]["captures"].items():
        entries = [trial["captures"][name] for trial in trials]
        width, height = deferred_on["size"]
        if any(entry["size"] != [width, height] for entry in entries):
            raise ValueError(f"Capture sizes differ for {name}")
        cells = [hdr(folder / f"{name}.rgba32f", width, height) for folder in folders]
        f0, d0, f1, d1 = cells
        forward_delta, deferred_delta = f1 - f0, d1 - d0
        valid = interior(f0)
        coverage = {}
        mask_path = folders[3] / f"{name}.mask"
        if mask_path.is_file():
            sampled = np.fromfile(mask_path, dtype=np.uint8).reshape(valid[::4, ::4].shape)
            for model, label in [(0, "sky_or_unclassified_or_motion"), (1, "standard"), (2, "prelit")]:
                model_mask = sampled == model
                coverage[label] = {
                    "sampled_pixels": int(np.count_nonzero(model_mask)),
                    **report_delta(
                        forward_delta[::4, ::4], deferred_delta[::4, ::4], threshold, model_mask & valid[::4, ::4]
                    ),
                }
        captures[name] = {
            "size": [width, height],
            "nonedge": report_delta(forward_delta, deferred_delta, threshold, valid),
            "raw_deferred_on_vs_forward_on": pair_images(folders[2], folders[3], name, width, height),
            "coverage_stride_4": coverage,
            "markers_f0_d0_f1_d1": [entry["markers"] for entry in entries],
        }
    return {"upscaling": trials[0]["upscaling"], "captures": captures}


def mixed(root):
    folder = root / "mixed-on"
    if not (folder / "summary.json").is_file():
        return {"missing": [str(folder)]}
    summary = load(folder / "summary.json")
    summary["evidence"] = (
        "Enabled F/D ownership and absolute color comparison. AO contribution requires off/on pairing."
    )
    return summary


def driver_results(root):
    records = {}
    for manifest in sorted(root.glob("driver-*.json"), key=lambda path: path.stat().st_mtime_ns):
        try:
            jobs = load(manifest)
        except json.JSONDecodeError:
            continue  # The serial runner may be replacing its status manifest.
        for job in jobs:
            name = job["job"]
            if manifest.name == "driver-all.json" and (root / f"first-attempt-{name}").is_dir():
                name = f"first-attempt-{name}"
            records[name] = job
    return records


def integration(root, expected_sha):
    records = driver_results(root)
    jobs = {"mixed-on": "sha256", "repeat-off": "sha256", "repeat-on": "sha256"}
    jobs.update({f"{name}-{driver}": "engine_sha256" for name in BENCHMARK_CASES for driver in BACKENDS})
    jobs.update({f"diagnostic-{driver}": "binary_sha256" for driver in BACKENDS})
    jobs.update({f"repeat-aa-{setting}": "sha256" for setting in ("off", "on")})
    jobs.update({
        f"first-attempt-{name}": key for name, key in list(jobs.items()) if (root / f"first-attempt-{name}").exists()
    })
    results = {}
    for name, key in jobs.items():
        folder = root / name
        result = {"runner": records.get(name)}
        summary_file = folder / "summary.json"
        if summary_file.is_file():
            try:
                summary = load(summary_file)
            except json.JSONDecodeError:
                summary = {}
            if summary:
                if expected_sha and summary[key] != expected_sha:
                    raise ValueError(f"{name} uses executable {summary[key]}, expected {expected_sha}")
                result["summary"] = summary
        if key == "sha256" and "summary" not in result:
            case = "mixed" if "mixed-on" in name else "repeat"
            result["partial_per_path"] = {
                report.parent.name: load(report) for report in sorted(folder.glob(f"*/{case}.json"))
            }
        job = result["runner"]
        if job is None:
            if name == "mixed-on" and (root / "mixed-on-retry.log").exists() and "summary" in result:
                result["status"] = "passed_from_per_path_reports"
                result["reproduction_arguments"] = [
                    "samples/deferred-benchmark/run_mixed_trial.py",
                    "--exe",
                    result["summary"]["binary"],
                    "--driver",
                    "both",
                    "--case",
                    "mixed",
                    "--ssao",
                    "--output",
                    "<new-directory>",
                ]
            else:
                result["status"] = "result_without_runner_status" if "summary" in result else "pending_or_unavailable"
        elif job["returncode"] != 0:
            result["status"] = "failed"
            log = root / f"{name}-contact-retry.log"
            if not log.is_file():
                log = root / f"{name.removeprefix('first-attempt-')}.log"
            if log.exists():
                result["runner_log_tail"] = log.read_text(encoding="utf-8", errors="replace")[-2500:].splitlines()
            errors = {}
            for engine_log in sorted(folder.glob("*/engine.log")):
                lines = engine_log.read_text(encoding="utf-8", errors="replace").splitlines()
                relevant = [line for line in lines if "ERROR:" in line or "failed" in line.lower()]
                if relevant:
                    errors[engine_log.parent.name] = relevant[-12:]
            if errors:
                result["engine_errors"] = errors
        else:
            result["status"] = "runner_passed" if "summary" in result else "missing_summary"
        results[name] = result
    return {"candidate_sha256": expected_sha, "jobs": results}


def write_march_archive(root, path):
    records = driver_results(root)
    entries = []
    for folder in sorted(root.glob("march-capture-*")):
        summary = folder / "summary.json"
        if not summary.is_file():
            continue
        entries.append(summary)
        for run in load(summary)["runs"]:
            run_folder = folder / run["run"]
            entries += sorted(run_folder.glob("*.mask"))
            entries.append(run_folder / "trial.json")
    if not entries:
        return
    with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        archive.writestr(
            "commands.json",
            json.dumps({name: job for name, job in records.items() if name.startswith("march-capture-")}, indent=2),
        )
        for entry in entries:
            archive.write(entry, entry.relative_to(root).as_posix())
        regions = {}
        for profile in ("original", "taa"):
            folders = [root / f"march-capture-{profile}-{setting}" for setting in ("off", "on")]
            if any(not (folder / "summary.json").is_file() for folder in folders):
                continue
            summaries = [load(folder / "summary.json") for folder in folders]
            matching(summaries, ["binary_sha256", "project_sha256", "scene_sha256", "profile", "frames", "warmup"])
            for driver in BACKENDS:
                groups = [
                    [folder / run["run"] for run in summary["runs"] if run["driver"] == driver and run["mode"] == mode]
                    for folder, summary in zip(folders, summaries)
                    for mode in ("forward", "deferred")
                ]
                for index, group in enumerate(zip(*groups)):
                    regions.update(write_march_crops(archive, group, f"{profile}/{driver}/{index + 1}"))
        archive.writestr("hdr-crops.json", json.dumps(regions, indent=2))


def write_march_crops(archive, folders, key):
    # Archive small windows of the original floats around the strongest
    # Forward+ response. Full capture files remain in the raw output.
    regions = {}
    captures = load(folders[3] / "trial.json")["captures"]
    for name, entry in captures.items():
        width, height = entry["size"]
        cells = [hdr(folder / f"{name}.rgba32f", width, height) for folder in folders]
        f0, _, f1, _ = cells
        magnitude = np.max(np.abs(f1[..., :3] - f0[..., :3]), axis=-1)
        y, x = np.unravel_index(magnitude.argmax(), magnitude.shape)
        crop_w, crop_h = min(width, 16), min(height, 16)
        left, top = (
            min(max(int(x) - crop_w // 2, 0), width - crop_w),
            min(max(int(y) - crop_h // 2, 0), height - crop_h),
        )
        stem = f"hdr-crops/{key}/{name}"
        for cell, image in zip(("f0", "d0", "f1", "d1"), cells):
            archive.writestr(f"{stem}-{cell}.rgba32f", image[top : top + crop_h, left : left + crop_w].tobytes())
        regions[stem] = {
            "source_size": [width, height],
            "rect": [left, top, crop_w, crop_h],
            "encoding": "little-endian float32 RGBA",
            "center_rule": "strongest Forward+ AO response",
        }
    return regions


def repeat(root, threshold, prefix="repeat"):
    folders = [root / f"{prefix}-{setting}" for setting in ("off", "on")]
    if any(not (folder / "summary.json").is_file() for folder in folders):
        return {"missing": [str(folder) for folder in folders if not (folder / "summary.json").is_file()]}
    summaries = [load(folder / "summary.json") for folder in folders]
    matching(summaries, ["sha256"])
    if [summary["ssao"] for summary in summaries] != [False, True]:
        raise ValueError("Unexpected repeat SSAO configuration")
    aa_folders = [root / f"repeat-aa-{setting}" for setting in ("off", "on")]
    aa = (
        [load(folder / "summary.json") for folder in aa_folders]
        if (prefix == "repeat" and all((folder / "summary.json").is_file() for folder in aa_folders))
        else []
    )
    for summary, repeated in zip(summaries, aa):
        matching([summary, repeated], ["sha256", "ssao"])
    results = {}
    for driver in sorted(summaries[1]["drivers"]):
        runs = [report for summary in summaries for report in summary["drivers"][driver]]
        for index, report in enumerate(runs):
            if report["requested"] != index % 2:
                raise ValueError("Unexpected repeat path order")
        paths = [folder / f"{driver}-{path}" for folder in folders for path in ("forward", "deferred")]
        results[driver] = {}
        for mask in runs[3]["cases_by_motion_bitmask"]:
            entries = [run["cases_by_motion_bitmask"][mask] for run in runs]
            width, height = entries[3]["internal_size"]
            if any(entry["internal_size"] != [width, height] for entry in entries):
                raise ValueError(f"Repeat internal sizes differ for {driver}/{mask}")
            filename = f"motion-{int(mask):02}.rgba32f"
            f0, d0, f1, d1 = [hdr(path / filename, width, height) for path in paths]
            forward_delta, deferred_delta = f1 - f0, d1 - d0
            owners = {kind: np.zeros((height, width), dtype=bool) for kind in ("moving", "static")}
            center_samples = []
            for samples in zip(*(entry["samples"] for entry in entries), strict=True):
                if any(
                    sample["pixel"] != samples[0]["pixel"] or sample["moving"] != samples[0]["moving"]
                    for sample in samples
                ):
                    raise ValueError(f"Repeat samples differ for {driver}/{mask}")
                x, y = samples[0]["pixel"]
                moving = samples[0]["moving"]
                owners["moving" if moving else "static"][y, x] = True
                center_samples.append({
                    "pixel": [x, y],
                    "moving": moving,
                    "observed_models_f0_d0_f1_d1": [sample["model"] for sample in samples],
                    "velocity_uv_f0_d0_f1_d1": [sample["velocity"] for sample in samples],
                    "forward_on_minus_off_rgb": forward_delta[y, x, :3].tolist(),
                    "deferred_on_minus_off_rgb": deferred_delta[y, x, :3].tolist(),
                })
            result = {
                "movement_and_ownership_pass": all(entry["ok"] for entry in entries),
                "capture_phases_f0_d0_f1_d1": repeat_phases(entries),
                "center_samples": center_samples,
                "center_pixels": {
                    kind: report_delta(forward_delta, deferred_delta, threshold, region)
                    for kind, region in owners.items()
                },
                "nonedge_whole_frame": capture_delta((f0, d0, f1, d1), threshold),
            }
            if aa:
                aa_entries = [
                    run["cases_by_motion_bitmask"][mask] for summary in aa for run in summary["drivers"][driver]
                ]
                aa_images = [
                    hdr(folder / f"{driver}-{mode}" / filename, width, height)
                    for folder in aa_folders
                    for mode in ("forward", "deferred")
                ]
                result["original_and_aa_capture_phases"] = repeat_phases(entries + aa_entries)
                result["aa_absolute_rgb"] = repeat_noise((f0, d0, f1, d1), aa_images, owners["moving"])
            results[driver][mask] = result
    return {"binary_sha256": summaries[0]["sha256"], "backends": results}


def repeat_phases(entries):
    fields = ("submit_serial", "target_submit_serial", "stationary_submissions", "projection_offset_ndc")
    phases = [{field: entry.get(field) for field in fields} for entry in entries]
    aligned = phases[0]["submit_serial"] is not None and all(phase == phases[0] for phase in phases)
    return {"aligned": aligned, "captures": phases}


def repeat_noise(images, repeated, moving):
    f0, d0, f1, d1 = images
    f0_repeat, d0_repeat, f1_repeat, d1_repeat = repeated
    inside = interior(f0)
    comparisons = dict(zip(("f0", "d0", "f1", "d1"), [b - a for a, b in zip(images, repeated)]))
    comparisons["forward_effect"] = (f1_repeat - f0_repeat) - (f1 - f0)
    comparisons["deferred_effect"] = (d1_repeat - d0_repeat) - (d1 - d0)
    result = {}
    for name, diff in comparisons.items():
        noise = np.max(np.abs(diff[..., :3]), axis=-1)
        result[name] = {
            "nonedge_p95": p95(noise[inside]),
            "nonedge_max": float(np.max(noise[inside], initial=0)),
            "motion_center_p95": p95(noise[moving]),
        }
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True, help="Validation output directory")
    parser.add_argument("--output", type=Path, help="Write four-way HDR and motion comparisons")
    parser.add_argument("--integration", type=Path, help="Also archive structured integration results")
    parser.add_argument("--march-archive", type=Path, help="Save March raw numerical metadata and masks")
    parser.add_argument("--candidate-sha", help="Reject results built with a different executable")
    parser.add_argument(
        "--threshold",
        type=float,
        default=0.001,
        help="Linear RGB absolute effect cutoff. Default is a descriptive cutoff, without A/A calibration.",
    )
    args = parser.parse_args()
    if not 0 < args.threshold < np.inf:
        parser.error("--threshold must be positive and finite")
    if not (args.output or args.integration or args.march_archive):
        parser.error("At least one output is required")
    if args.output:
        result = {
            "threshold": args.threshold,
            "threshold_calibration": "March descriptive cutoff; repeat A/A reported separately",
            "edge_mask": "Forward-off HDR contrast proxy; prepass depth/normal unavailable in these captures",
            "march_original": march(args.root, "original", args.threshold),
            "march_taa": march(args.root, "taa", args.threshold),
            "mixed_on": mixed(args.root),
            "repeat": repeat(args.root, args.threshold),
            "repeat_first_attempt": repeat(args.root, args.threshold, "first-attempt-repeat"),
        }
        records = driver_results(args.root)
        result["commands"] = {name: job for name, job in records.items() if name.startswith("march-capture-")}
        if args.candidate_sha:
            for field in ("march_original", "march_taa", "mixed_on", "repeat", "repeat_first_attempt"):
                item = result[field]
                sha = item.get("binary_sha256", item.get("sha256"))
                if sha is not None and sha != args.candidate_sha:
                    raise ValueError(f"{field} uses executable {sha}, expected {args.candidate_sha}")
        args.output.write_text(json.dumps(result, indent=2, allow_nan=False), encoding="utf-8")
    if args.integration:
        args.integration.write_text(
            json.dumps(integration(args.root, args.candidate_sha), indent=2, allow_nan=False), encoding="utf-8"
        )
    if args.march_archive:
        write_march_archive(args.root, args.march_archive)


if __name__ == "__main__":
    main()
