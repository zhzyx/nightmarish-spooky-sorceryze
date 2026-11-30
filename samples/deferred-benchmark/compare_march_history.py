"""Measure disocclusion and stationary-region flicker in matched March history clips."""

import argparse
import json
from pathlib import Path

import numpy as np
from PIL import Image


def load_clip(directory):
    count = json.loads((directory / "trial.json").read_text(encoding="utf-8"))["history_clip"]["frames_after_reveal"]
    frames = [directory / f"reveal-{i:02d}.png" for i in range(count + 1)]
    if count < 1 or not all(frame.is_file() for frame in frames):
        raise ValueError(f"Incomplete reveal sequence in {directory}")
    return np.stack([np.asarray(Image.open(path).convert("RGB"), dtype=np.float32) for path in frames])


def p95(values):
    return float(np.quantile(values, 0.95))


def first_settled(errors, threshold):
    for frame in range(len(errors)):
        if max(errors[frame:]) <= threshold:
            return frame + 1
    return None


def summarize(clear_root, covered_root, repeat_root, driver):
    clear, covered = {}, {}
    for mode in ("forward", "deferred"):
        run = f"{driver}-{mode}-1"
        clear[mode] = load_clip(clear_root / run)
        covered[mode] = load_clip(covered_root / run)
    repeat = load_clip(repeat_root / f"{driver}-forward-1")
    if any(clip.shape != repeat.shape for clip in [*clear.values(), *covered.values()]):
        raise ValueError(f"Different capture sizes or sequence lengths on {driver}")
    mask = np.max(np.abs(covered["forward"][0] - clear["forward"][0]), axis=2) > 64
    if mask.sum() < 100:
        raise ValueError(f"No visible blocker on {driver}")
    noise = [p95(np.max(np.abs(a - b), axis=2)[mask]) for a, b in zip(clear["forward"][1:], repeat[1:])]
    threshold = max(2.0, max(noise) + 1.0)
    weights = np.asarray([0.2126, 0.7152, 0.0722], dtype=np.float32)
    stable = np.std(clear["forward"] @ weights, axis=0) <= 1.0
    if not stable.any():
        raise ValueError(f"No stationary pixels on {driver}")
    values = {}
    for mode in ("forward", "deferred"):
        residuals = np.max(np.abs(covered[mode][1:] - clear[mode][1:]), axis=3)
        vector = [p95(frame[mask]) for frame in residuals]
        change = np.diff(clear[mode] @ weights, axis=0)[:, stable]
        values[mode] = {
            "post_reveal_p95_codes": vector,
            "first_settled_frame": first_settled(vector, threshold),
            "clear_luma_frame_difference_rms_codes": float(np.sqrt(np.mean(change**2))),
        }
    extra = (covered["deferred"] - clear["deferred"]) - (covered["forward"] - clear["forward"])
    return {
        "reveal_frames": len(repeat) - 1,
        "affected_pixels": int(mask.sum()),
        "stationary_pixels": int(stable.sum()),
        "forward_repeat_p95_codes": noise,
        "threshold_codes": threshold,
        "excess_disocclusion_p95_codes": [p95(np.max(np.abs(f), axis=2)[mask]) for f in extra[1:]],
        "modes": values,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("clear", "occluded", "forward_repeat", "output"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    settings = [
        json.loads((path / "summary.json").read_text(encoding="utf-8"))
        for path in (args.clear, args.occluded, args.forward_repeat)
    ]
    for key in ("binary_sha256", "project_sha256", "scene_sha256", "profile", "warmup"):
        if len({item[key] for item in settings}) != 1:
            raise ValueError(f"History controls differ in {key}")
    result = {
        driver: summarize(args.clear, args.occluded, args.forward_repeat, driver) for driver in ("d3d12", "vulkan")
    }
    args.output.write_text(json.dumps(result, indent=2, allow_nan=False), encoding="utf-8")


if __name__ == "__main__":
    main()
