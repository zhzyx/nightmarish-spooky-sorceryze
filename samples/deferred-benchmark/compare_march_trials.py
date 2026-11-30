"""Compare paired March captures (NumPy/Pillow), or summarize paired performance samples."""

import argparse
import json
from pathlib import Path

import numpy as np
from PIL import Image


def photograph(path):
    return np.asarray(Image.open(path).convert("RGB"), dtype=np.float32) / 255.0


def pair_images(ref, candidate, name, width, height):
    reference = np.fromfile(ref / (name + ".rgba32f"), dtype="<f4").reshape(height, width, 4)
    image = np.fromfile(candidate / (name + ".rgba32f"), dtype="<f4").reshape(height, width, 4)
    if not np.isfinite(reference).all() or not np.isfinite(image).all():
        raise ValueError(f"Nonfinite HDR: {name}")
    pixels = reference[:, :, :3]
    magnitude = np.max(np.abs(pixels), axis=2)
    delta = np.max(np.abs(image[:, :, :3] - pixels), axis=2)
    relative = delta / np.maximum(magnitude, 0.02)
    edges = np.zeros(relative.shape, dtype=bool)
    for axis in (0, 1):
        adjacent = np.roll(pixels, 1, axis=axis)
        change = np.max(np.abs(pixels - adjacent), axis=2) > np.maximum(magnitude * 0.08, 0.015)
        edges |= change | np.roll(change, -1, axis=axis)
    ldr = np.max(np.abs(photograph(ref / (name + ".png")) - photograph(candidate / (name + ".png"))), axis=2)
    return {
        "hdr_rel_p95": float(np.quantile(relative[~edges], 0.95)),
        "hdr_rel_p95_all": float(np.quantile(relative, 0.95)),
        "hdr_abs_p95": float(np.quantile(delta, 0.95)),
        "hdr_abs_max": float(delta.max()),
        "hdr_alpha_different": int(np.count_nonzero(reference[:, :, 3] != image[:, :, 3])),
        "nonedge_pixels": int(np.count_nonzero(~edges)),
        "display_abs_p95": float(np.quantile(ldr, 0.95)),
        "display_rgb_rmse": float(
            np.sqrt(np.mean((photograph(ref / (name + ".png")) - photograph(candidate / (name + ".png"))) ** 2))
        ),
    }


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("trial", type=Path)
    p.add_argument("--output", type=Path, required=True)
    args = p.parse_args()
    summary = json.loads((args.trial / "summary.json").read_text())
    results = {}
    for driver in sorted({run["driver"] for run in summary["runs"]}):
        groups = {
            mode: [run for run in summary["runs"] if run["driver"] == driver and run["mode"] == mode]
            for mode in ("forward", "deferred")
        }
        data = {"timing": {}, "captures": {}}
        for name in ("south", "overview", "crossing", "keep", "walk"):
            timing = {}
            for metric in ("wall", "cpu", "gpu"):
                columns = {}
                for mode, runs in groups.items():
                    block = np.asarray([run["metrics"][name][metric] for run in runs])
                    columns[mode] = np.median(block, axis=0).tolist()
                paired = np.asarray([
                    np.subtract(d["metrics"][name][metric], f["metrics"][name][metric])
                    for f, d in zip(groups["forward"], groups["deferred"], strict=True)
                ])
                columns["paired_delta_ms"] = paired.tolist()
                timing[metric] = columns
            data["timing"][name] = timing
        if summary["capture"]:
            for a, b in zip(groups["forward"], groups["deferred"], strict=True):
                fwd, deferred = args.trial / a["run"], args.trial / b["run"]
                report = json.loads((deferred / "trial.json").read_text())
                for name, entry in report["captures"].items():
                    values = pair_images(fwd, deferred, name, *entry["size"])
                    values.update(markers=entry["markers"], mask_counts=entry["coverage_at_stride_4"])
                    data["captures"][name] = values
                clips = [
                    photograph(deferred / f"motion-{i:02}.png") - photograph(fwd / f"motion-{i:02}.png")
                    for i in range(1, 4)
                ]
                data["walk_temporal_delta_rms"] = float(np.sqrt(np.mean(np.diff(clips, axis=0) ** 2)))
        results[driver] = data
    args.output.write_text(json.dumps(results, indent=2, allow_nan=False), encoding="utf-8")


if __name__ == "__main__":
    main()
