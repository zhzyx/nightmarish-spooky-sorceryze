"""Measure four matched Forward+/Deferred and SSAO off/on cells on one GPU."""

import argparse
import statistics
from pathlib import Path

import run_benchmark as bench


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exe", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--drivers", nargs="+", choices=("vulkan", "d3d12"), default=["d3d12", "vulkan"])
    parser.add_argument("--scenes", nargs="+", choices=("opaque", "combined"), default=["opaque", "combined"])
    parser.add_argument("--rounds", type=int, default=4)
    parser.add_argument("--frames", type=int, default=120)
    parser.add_argument("--warmup", type=int, default=150)
    args = parser.parse_args()
    if args.rounds < 2:
        parser.error("at least two rounds are required for same-path variation")
    output = bench.output_dir(args.output)
    report = {
        "binary_sha256": bench.digest(args.exe),
        "resolution": [1920, 1080],
        "frames": args.frames,
        "warmup": args.warmup,
        "rounds": args.rounds,
        "runs": [],
        "groups": {},
    }
    modes = {"F": "forward", "D": "deferred"}
    # Balanced first/last positions for each cell over four rounds.
    orders = ("F0 D0 D1 F1", "D0 F1 F0 D1", "F1 D1 D0 F0", "D1 F0 F1 D0")
    projects = []
    try:
        for index in range(args.rounds):
            for backend in args.drivers if index % 2 == 0 else args.drivers[::-1]:
                for scene in args.scenes if index % 2 == 0 else args.scenes[::-1]:
                    lights = 64 if scene == "combined" else 1
                    for cell in orders[index % 4].split():
                        mode = modes[cell[0]]
                        invocation = [
                            "--exe",
                            str(args.exe),
                            "--driver",
                            backend,
                            "--scene",
                            scene,
                            "--size",
                            "1920x1080",
                            "--frames",
                            str(args.frames),
                            "--warmup",
                            str(args.warmup),
                        ]
                        if cell[1] == "1":
                            invocation.append("--ssao")
                        settings = bench.get_args(invocation)
                        name = f"{backend}-{scene}-r{index + 1}-{cell}"
                        print(name, flush=True)
                        result = bench.run_engine(settings, output / name, mode, lights, "timing", projects)
                        if result.get("failure"):
                            raise RuntimeError(f"{name}: {result['failure']}")
                        report["runs"].append({
                            "backend": backend,
                            "scene": scene,
                            "cell": cell,
                            "round": index + 1,
                            "directory": name,
                            "gpu": result["adapter"],
                            "path_counts": result["path_counts"],
                            "timing": result["timing"][mode],
                        })
                        bench.save_json(output / "summary.json", report)
        for backend in args.drivers:
            for scene in args.scenes:
                rows = [r for r in report["runs"] if r["backend"] == backend and r["scene"] == scene]
                cells = {}
                for cell in orders[0].split():
                    values = [r["timing"]["gpu_ms"] for r in rows if r["cell"] == cell]
                    cells[cell] = {
                        k: {
                            "median_ms": statistics.median(v[k] for v in values),
                            "same_path_span_ms": max(v[k] for v in values) - min(v[k] for v in values),
                        }
                        for k in ("p50", "p95")
                    }
                report["groups"][f"{backend}/{scene}"] = cells
    finally:
        report["retained_project_copies"] = bench.clean_project_copies(projects)
        bench.save_json(output / "summary.json", report)


if __name__ == "__main__":
    main()
