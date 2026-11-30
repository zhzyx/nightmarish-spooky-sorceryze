"""Verify whole-view HZB bypass using the same warehouse and rendering inputs on each side."""

import argparse
import json
from pathlib import Path

from verify_gpu_scene_hzb import EXPECTED, SETTINGS, compare_images, launch


def verify(binary, output, driver):
    results = {}
    for case, prepass, msaa in [("single_sample_without_prepass", False, 0), ("prepass_with_msaa", True, 1)]:
        captures = []
        for enabled in (False, True):
            mode = f"a_{case}_{'on' if enabled else 'off'}"
            SETTINGS[mode] = (prepass, True, False, enabled)
            capture, data, log = launch(
                binary, output, driver, mode, extra_rendering_settings=f"anti_aliasing/quality/msaa_3d={msaa}"
            )
            if data["msaa_3d"] != msaa or data["depth_prepass"] != prepass or set(data["stages"]) != set(EXPECTED):
                raise ValueError(f"Missing fixture or config evidence in {capture}")
            if "GPUScene HZB:" in log:
                raise ValueError(f"HZB ran in a view that should bypass it in {capture}")
            captures.append(capture)
        for stage in EXPECTED:
            compare_images(Path(f"{captures[0]}.{stage}.png"), Path(f"{captures[1]}.{stage}.png"))
        results[case] = {"matching_color_images": len(EXPECTED), "root_msaa_3d": msaa, "depth_prepass": prepass}
    return results


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    folder = args.output.resolve()
    folder.mkdir(parents=True, exist_ok=True)
    for backend in ("vulkan", "d3d12"):
        summary = verify(args.binary.resolve(), folder, backend)
        (folder / f"{backend}-fallback-summary.json").write_text(json.dumps(summary, indent=2), encoding="utf8")
