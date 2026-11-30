"""Run SSAO mixed-surface HDR/attachment and viewport lifecycle verification on a real RD."""

import argparse
import array
import hashlib
import json
import math
import os
import shutil
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
STAGES = ("Deferred GBuffer", "Deferred Lighting", "Deferred Opaque End")


def sha(path):
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1048576), b""):
            digest.update(block)
    return digest.hexdigest()


def run(exe, output, driver, path, reverse):
    case = output / driver / (path + ("_reverse" if reverse else ""))
    case.mkdir(parents=True, exist_ok=False)
    project = case / "project"
    project.mkdir()
    for name in ("ssao_fixture.gd", "ssao_fixture.tscn"):
        shutil.copyfile(HERE / name, project / name)
    config = (HERE / "project.godot").read_text(encoding="utf-8").replace("benchmark.tscn", "ssao_fixture.tscn")
    config = config.replace("opaque_shading=0", "opaque_shading=" + str(int(path == "deferred")))
    (project / "project.godot").write_text(config, encoding="utf-8")
    command = [
        str(exe),
        "--path",
        str(project),
        "--rendering-method",
        "forward_plus",
        "--rendering-driver",
        driver,
        "--audio-driver",
        "Dummy",
        "--verbose",
        "--disable-render-loop",
        "--gpu-profile",
        "--max-fps",
        "0",
        "--log-file",
        str(case / "engine.log"),
    ]
    env = dict(os.environ, SSAO_FIXTURE_OUTPUT=str(case), SSAO_REVERSE=str(int(reverse)))
    with (case / "process.log").open("wb") as log:
        completed = subprocess.run(
            command,
            env=env,
            stdout=log,
            stderr=subprocess.STDOUT,
            timeout=300,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
    if completed.returncode or not (case / "manifest.json").is_file():
        raise RuntimeError("Engine capture failed: " + str(case))
    return case


def read(case, key, records):
    record = records[key]
    data = array.array("f")
    data.frombytes((case / record["file"]).read_bytes())
    if len(data) != math.prod(record["size"]) * 12 or any(not math.isfinite(x) for x in data):
        raise ValueError("Invalid attachment data: " + str(case / record["file"]))
    return data


def percentile(values, fraction=0.95):
    if not values:
        return None
    values.sort()
    return values[min(len(values) - 1, math.ceil(fraction * len(values)) - 1)]


def location(x, y, w, h, view):
    # Orthographic centers at +/-1.05 and +0.32 world units; floor and silhouettes separately.
    X = (x + 0.5 - w / 2) * 4.8 / h * (1 if view == "A" else -1)
    Y = (y + 0.5 - h / 2) * 4.8 / h
    if -1.55 < X < -0.55 and -0.48 < Y < 0.05:
        return "rough_metal"
    if -0.25 < X < 0.90 and -0.25 < Y < 0.13:
        return "prelit"
    if 1.52 < X < 1.98 and -0.18 < Y < 0.02:
        return "unshaded"
    return "receivers"


def quality(fc, dc, fr, dr, direct, channel, view):
    key = f"d{direct:d}_c{channel:d}_s"

    def grab(case, records, on, repeat=False):
        return read(case, key + str(on) + ("_repeat_" if repeat else "_") + view, records)

    f0, f1, d0, d1 = [grab(case, rec, on) for case, rec in ((fc, fr), (dc, dr)) for on in (0, 1)]
    aa = [grab(case, rec, on, True) for case, rec in ((fc, fr), (dc, dr)) for on in (0, 1)]
    w, h = fr[key + "1_" + view]["size"]
    pixels = range(0, len(f0), 12)
    repeat_noise = [
        max(abs(a[i + k] - b[i + k]) for k in range(3)) for a, b in zip((f0, f1, d0, d1), aa) for i in pixels
    ]
    noise_floor = percentile(repeat_noise, 0.999)
    threshold = max(0.0002, 4 * noise_floor)
    groups = {}
    depth_max = normal_max = 0.0
    ao_errors = []
    for i in pixels:
        x, y = i // 12 % w, i // 12 // w
        z = f1[i + 5]
        depth_max = max(depth_max, abs(z - d1[i + 5]))
        normal_max = max(normal_max, max(abs(f1[i + k] - d1[i + k]) for k in range(8, 12)))
        # Identify discontinuities only from the reference depth and normals.
        edge = x in (0, w - 1) or y in (0, h - 1)
        if not edge:
            for j in (i - 12, i + 12, i - 12 * w, i + 12 * w):
                if abs(z - f1[j + 5]) > 0.003 or max(abs(f1[i + k] - f1[j + k]) for k in range(8, 11)) > 0.12:
                    edge = True
                    break
        reg = "sky" if z == 0 else location(x, y, w, h, view)
        fdelta = [f1[i + k] - f0[i + k] for k in range(3)]
        ddelta = [d1[i + k] - d0[i + k] for k in range(3)]
        fmag, dmag = max(map(abs, fdelta)), max(map(abs, ddelta))
        residual = max(abs(a - b) for a, b in zip(fdelta, ddelta))
        worst_channel = max(range(3), key=lambda k: abs(fdelta[k] - ddelta[k]))
        source_scale = max(
            abs(f0[i + worst_channel]),
            abs(f1[i + worst_channel]),
            abs(d0[i + worst_channel]),
            abs(d1[i + worst_channel]),
        )
        ulp = max(2**-24, 2 ** (math.frexp(source_scale)[1] - 11)) if source_scale else 2**-24
        if not edge and z != 0:
            ao_errors.append(abs(round(f1[i + 4] * 255) - round(d1[i + 4] * 255)))
        for name in ("all", reg):
            g = groups.setdefault(
                name,
                {
                    "union": 0,
                    "intersection": 0,
                    "interior_abs_error": [],
                    "interior_error": [],
                    "edge_error": [],
                    "quiet_abs": [],
                    "residual_ulp": [],
                    "baseline_abs": [],
                    "relative_over_001": [],
                    "relative_over_4ulp": [],
                    "models": {},
                    "unshaded_color_error": 0.0,
                    "n": 0,
                },
            )
            model = int(d1[i + 6])
            g["models"][model] = g["models"].get(model, 0) + 1
            if name == "unshaded":
                g["unshaded_color_error"] = max(
                    g["unshaded_color_error"], max(abs(f0[i + k] - t) for k, t in enumerate((0.6, 0.15, 0.8)))
                )
            g["n"] += 1
            g["union"] += max(fmag, dmag) > threshold
            g["intersection"] += min(fmag, dmag) > threshold
            if fmag > threshold:
                g["edge_error" if edge else "interior_error"].append(residual / fmag)
                if not edge:
                    g["interior_abs_error"].append(residual)
                    g["residual_ulp"].append(residual / ulp)
                    g["baseline_abs"].append(abs(d0[i + worst_channel] - f0[i + worst_channel]))
                    if fmag > 0.01:
                        g["relative_over_001"].append(residual / fmag)
                    if fmag > 4 * ulp:
                        g["relative_over_4ulp"].append(residual / fmag)
                    if "example" not in g and residual and residual / fmag >= 0.02:
                        k = worst_channel
                        g["example"] = {
                            "x": x,
                            "y": y,
                            "channel": k,
                            "f0": f0[i + k],
                            "f1": f1[i + k],
                            "d0": d0[i + k],
                            "d1": d1[i + k],
                            "local_half_ulp": ulp,
                        }
            g["quiet_abs"].append(max(fmag, dmag))
    for g in groups.values():
        for field in ("residual_ulp", "baseline_abs", "relative_over_001", "relative_over_4ulp"):
            values = g.pop(field)
            g[field + "_n"] = len(values)
            g[field + "_p95"] = percentile(values)
        g["iou"] = g["intersection"] / g["union"] if g["union"] else None
        g["interior_n"] = len(g["interior_error"])
        g["p95_relative"] = percentile(g.pop("interior_error"))
        g["p95_absolute"] = percentile(g.pop("interior_abs_error"))
        g["edge_p95_relative"] = percentile(g.pop("edge_error"))
        g["p95_abs_response"] = percentile(g.pop("quiet_abs"))
    material_pass = True
    for name in ("all", "receivers", "rough_metal", "prelit"):
        g = groups[name]
        g["pass"] = (
            (g["iou"] >= 0.95 and g["p95_relative"] is not None and g["p95_relative"] <= 0.02)
            if g["union"]
            else g["p95_abs_response"] <= threshold
        )
        material_pass = material_pass and g["pass"]
    for name, model in (("rough_metal", 1), ("prelit", 2), ("unshaded", 2)):
        g = groups[name]
        g["correct_model"] = g["models"].get(model, 0) == g["n"] and g["n"] > 0
        material_pass = material_pass and g["correct_model"]
    overall = groups["all"]
    ao = percentile(ao_errors)
    return {
        "threshold": threshold,
        "aa_p999": noise_floor,
        "groups": groups,
        "ao_p95_codes": ao,
        "depth_max": depth_max,
        "normal_max": normal_max,
        "pass": material_pass
        and groups["unshaded"]["unshaded_color_error"] < 0.001
        and depth_max < 1e-6
        and normal_max < 1e-6
        and overall["iou"] is not None
        and overall["iou"] >= 0.95
        and overall["p95_relative"] is not None
        and overall["p95_relative"] <= 0.02
        and ao is not None
        and ao <= 1
        and groups.get("sky", {}).get("p95_abs_response", 1) <= threshold
        and groups.get("unshaded", {}).get("p95_abs_response", 1) <= threshold,
    }


def analyze(output, driver):
    result = {"quality": {}, "routes": {}, "lifecycle": {}}
    manifests = {}
    for name in ("forward", "deferred", "deferred_reverse"):
        case = output / driver / name
        raw = json.loads((case / "manifest.json").read_text(encoding="utf-8"))
        if raw["failure"] or raw["driver"] != driver or raw["opaque_shading"] != int(name.startswith("deferred")):
            raise ValueError("Invalid fixture or driver: " + str(case))
        rec = raw["records"]
        manifests[name] = rec
        bad_routes = []
        for key, item in rec.items():
            names = item["markers"]
            unsupported = key == "B_tiny_B"
            wants_deferred = name.startswith("deferred") and not unsupported
            markers = STAGES if wants_deferred else ("Forward Opaque", "Forward Opaque End")
            opposite = "Forward Opaque" if wants_deferred else STAGES[0]
            found = all(m in names for m in markers) and opposite not in names
            if wants_deferred:
                found = found and "Deferred Forward Material" in names and item["instance_allocated"]
            found = found and all(names.index(a) < names.index(b) for a, b in zip(markers, markers[1:]))
            if key == "B_ssr_B":
                found = found and "SSR History Warmup" in names and "SSR Result Ready" not in names
            if key == "B_ssr_warm_B":
                found = found and "Process SSR" in names and "SSR Result Ready" in names
            ao = item["ssao"] and key != "B_tiny_B"
            found = found and (("Process SSAO" in names) == ao)
            if ao:
                found = found and item["ao_allocated"] and item["normal_allocated"]
            if not found:
                bad_routes.append(key)
        log = (case / "engine.log").read_text(encoding="utf-8", errors="replace")
        renderer_errors, loader_messages = [], []
        lines = log.splitlines()
        for i, line in enumerate(lines):
            if not line.lstrip().startswith(("ERROR:", "SCRIPT ERROR:")):
                continue
            detail = lines[i + 1].strip() if i + 1 < len(lines) else ""
            if (
                driver == "vulkan"
                and line.startswith("ERROR: GENERAL - Message Id Number: 0 | Message Id Name: Loader Message")
                and detail.startswith("loader_get_json: Failed to open JSON file ")
                and detail.endswith(("EOSOverlayVkLayer-Win32.json", "EOSOverlayVkLayer-Win64.json"))
            ):
                loader_messages.append(detail)
            else:
                renderer_errors.append(line + " " + detail)
        if name.startswith("deferred") and "ssao_input_unavailable" not in log:
            bad_routes.append("missing_tiny_input_diagnostic")
        result["routes"][name] = {
            "cases": len(rec),
            "failed": bad_routes,
            "renderer_errors": renderer_errors,
            "host_loader_messages": loader_messages,
        }
        failures = []
        for view in ("A", "B"):
            base = read(case, "d1_c1_s1_" + view, rec)
            keys = [key for key in rec if key.startswith("B_") and key.endswith("_" + view)]
            for key in keys:
                if view == "B" and not key.startswith("B_restored"):
                    continue
                actual = read(case, key, rec)
                if len(base) != len(actual) or any(
                    abs(base[i + k] - actual[i + k]) > 0.0002 for i in range(0, len(base), 12) for k in (0, 1, 2, 4, 5)
                ):
                    failures.append(key)
        tiny_on = read(case, "B_tiny_B", rec)
        tiny_off = read(output / driver / "forward", "B_tiny_off_B", manifests["forward"])
        if any(abs(tiny_on[i + k] - tiny_off[i + k]) > 0.0002 for i in range(0, len(tiny_on), 12) for k in (0, 1, 2)):
            failures.append("tiny_fallback_HDR_differs_from_off")
        sizes = {"B_tiny_B": [30, 30], "B_31x30_B": [31, 30], "B_30x31_B": [30, 31], "B_123x95_B": [123, 95]}
        failures.extend(key for key, size in sizes.items() if rec[key]["size"] != size)
        order_deltas = {}
        result["lifecycle"][name] = {"failed": failures, "order_deltas": order_deltas}
        if name == "deferred_reverse":
            for key in rec:
                a = read(case, key, rec)
                b = read(output / driver / "deferred", key, manifests["deferred"])
                channels = (0, 1, 2, 4, 5) if rec[key]["ssao"] and key != "B_tiny_B" else (0, 1, 2, 5)
                if len(a) != len(b) or any(
                    abs(a[i + k] - b[i + k]) > 0.0002 for i in range(0, len(a), 12) for k in channels
                ):
                    failures.append("reverse_order_" + key)
                    order_deltas[key] = {}
                    for ch in channels:
                        offsets = [i for i in range(ch, len(a), 12) if abs(a[i] - b[i]) > 0.0002]
                        if offsets:
                            width = rec[key]["size"][0]
                            xs = [i // 12 % width for i in offsets]
                            ys = [i // 12 // width for i in offsets]
                            order_deltas[key][ch] = {
                                "pixels": len(offsets),
                                "bounds": [min(xs), min(ys), max(xs), max(ys)],
                                "max_abs": max(abs(a[i] - b[i]) for i in offsets),
                            }
    fc, dc = output / driver / "forward", output / driver / "deferred"
    for direct in (0, 1):
        for channel in (0, 1):
            for view in ("A", "B"):
                label = f"direct{direct:d}_channel{channel:d}_{view}"
                result["quality"][label] = quality(
                    fc, dc, manifests["forward"], manifests["deferred"], direct, channel, view
                )
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exe", type=Path)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--driver", choices=("d3d12", "vulkan"), required=True)
    parser.add_argument("--analyze-only", action="store_true")
    args = parser.parse_args()
    output = args.output.resolve()
    if not args.analyze_only:
        exe = args.exe.resolve()
        for mode, reverse in (("forward", False), ("deferred", False), ("deferred", True)):
            run(exe, output, args.driver, mode, reverse)
        (output / args.driver / "candidate.sha256").write_text(sha(exe) + "\n")
    result = analyze(output, args.driver)
    report = output / args.driver / "analysis.json"
    report.write_text(json.dumps(result, indent=2, allow_nan=False) + "\n")
    print(report)
    return int(
        any(not v["pass"] for v in result["quality"].values())
        or any(v["renderer_errors"] for v in result["routes"].values())
        or any(v["failed"] for group in ("routes", "lifecycle") for v in result[group].values())
    )


if __name__ == "__main__":
    sys.exit(main())
