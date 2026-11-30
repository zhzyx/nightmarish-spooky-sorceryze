# Godot Deferred benchmark

Run with Python 3.8+ and a Windows Forward+ Vulkan build. From the worktree root:

```powershell
# Quick Forward check on a build with the original Render Opaque Pass marker
python samples/deferred-benchmark/run_benchmark.py --mode forward --allow-legacy-forward --smoke --phase all --verify-lights

# Formal timing. 750 warmup submissions and 600 completed samples per path and light count.
python samples/deferred-benchmark/run_benchmark.py --exe bin/godot.windows.editor.x86_64.exe --mode both --lights 1 64 256 --warmup 750 --frames 600 --repeat 3

# Independent image, linear HDR and effective light checks at the same resolution.
python samples/deferred-benchmark/run_benchmark.py --exe bin/godot.windows.editor.x86_64.exe --mode both --phase capture --lights 1 64 256 --verify-lights

# Overlapping transparent panes stay compatible with Deferred. A material explicitly writing fragment depth triggers view-wide Forward+ fallback.
python samples/deferred-benchmark/run_benchmark.py --mode both --phase capture --smoke --scene transparent
python samples/deferred-benchmark/run_benchmark.py --mode both --phase all --smoke --scene fallback
```

Use `--size 3840x2160` for 4K, `--lights 256` for a targeted rerun, and a distinct `--output` for each candidate or optimization. Runs are sequential. `--repeat` reverses the path order on even repetitions. The default warmup is 180 submissions. A cold pipeline cache can cause early Forward fallback while Deferred geometry PSOs compile. All measured submissions must use the expected path. The runner saves results beside itself by default. Evidence includes the executable SHA-256, effective project settings, command, adapter, engine logs and each run's status.

## Scene and measurement

- `benchmark.tscn` builds a static plate and metal sphere using Burley/GGX, constant ambient, disabled reflections, and a fixed orthographic camera. The central 7×7 ROI sits on the plate. The transparent scene adds overlapping red and blue panes at different depths. The Omni have deterministic colors and positions, zero emitter size, matching layers, and disabled shadows, projection textures and distance fade.
- Each invocation runs a fresh project copy with `rendering/renderer/forward_plus/opaque_shading` set to 0 or 1 before startup. The no-focus window is minimized and a manually drawn SubViewport uses the real Vulkan device. The runner uses the main Godot executable. Godot changes its process working directory for `--path`. After the subprocesses exit, the runner retries cleanup for transient Windows sharing violations and records any remaining project copies in the batch summary.
- After the scene has entered the tree, the static timing loop submits `force_draw(false)` in batches of 128. It yields to the main loop between batches. `--batch-size` overrides the batch length. Capture and single-light probes retain per-frame scene updates. Both paths must use the same batch length for a comparison.
- `frames.jsonl` contains viewport GPU nanoseconds, CPU microseconds, marker deltas, query indices, observed path, CPU submit gaps and batch boundaries. A unique submit serial appears in the same GPU query batch as `vp_begin` and `vp_end`. The engine's captured frame index is also recorded and can repeat with manual rendering. Per-run `summary.json` reports path counts, P50/P95, pass timings and in-batch submit gaps. A candidate requires the exact engine path markers. Stock Forward smoke labels its legacy opaque interval as a proxy. The RD memory values are allocator snapshots.
- The capture process attaches a passive compositor callback after transparency and before tonemap. A diagnostic compute pass samples internal HDR with `texelFetch` and asynchronously reads a private FP32 storage buffer. It writes `linear-hdr.exr`, little-endian `linear-hdr.rgba32f`, and `preview.png`. The timing process runs without the probe. The batch comparison checks linear RGB P95 against 2% for the fixed ROI and non-edge samples, with a denominator floor of 0.05. It also reports edge error and alpha coverage.
- With `--verify-lights`, each light alone must increase linear ROI luminance by more than 0.0002 over a no-light reference. The sum of individual deltas must agree with the all-lights response within the larger of 0.004 luminance or 2%. `run.json` records the all-lights and individual responses.
- Compare timings only for matching scene, resolution, coverage, actual path and effective ROI work. The repeat statistic reports whether the GPU P50 difference exceeds same-path variation. Confirm HDR agreement and full viewport timing before attributing a gain to an optimization.

## Directional lights, shadows and indirect terrain

`--scene sun` adds a directional light. `sun-shadow` adds four blended cascades, objects that cast shadows, and receivers at different depths. `omni-shadow` and `spot-shadow` exercise the local shadow atlas. The light count argument specifies additional ordinary omni lights. Use `--lights 0` to isolate a single directional or shadow-casting light. `--soft-shadows` selects a finite emitter, `--omni-dual-paraboloid` selects the alternative omni shadow projection, and `--contact-shadows` enables the directional screen-space contact pass. Use `--two-suns` to add a second shadowed directional light or `--with-glass` to draw overlapping transparent geometry after the opaque pass.

`--scene terrain` creates a Terrain3D with a native heightfield, default terrain material and GPU-selected MultiMesh tiles. `combined` adds a shadow-casting sphere and a directional light to the same ridged terrain. The scene stays static during timing. `--raw-terrain` exercises the separate RenderingServer registration using an indexed indirect draw supplied by the caller.

```powershell
python samples/deferred-benchmark/run_benchmark.py --exe bin/deferred-2251-v2/godot.windows.editor.x86_64.exe --phase timing --scene combined --lights 0 64 --size 1920x1080 --warmup 450 --frames 300 --repeat 3
python samples/deferred-benchmark/run_benchmark.py --exe bin/deferred-2251-v2/godot.windows.editor.x86_64.exe --phase capture --scene combined --lights 64 --size 1920x1080
python samples/deferred-benchmark/run_benchmark.py --exe bin/deferred-2251-v2/godot.windows.editor.x86_64.exe --phase capture --scene sun-shadow --contact-shadows --lights 0
```

The image run disables one effect at a time. It saves the linear HDR reference and control images, counts pixels that actually respond, and compares the effect in both paths. The affected regions must overlap with intersection-over-union of at least 0.95 and an RGB effect P95 of at most 2%. In the combined case, sampled pixels must both lose their receiver when terrain is hidden and brighten when shadows are disabled. A separate terrain-casting control toggles only the terrain's shadow-caster state. Time queries check for actual indirect terrain submissions. Native rendering errors fail the run.

## Mixed opaque ownership

Run the same deterministic geometry with both depth orderings and both coplanar priority orderings. The fixture compares every linear HDR pixel and verifies GBuffer owner classes, GPU pass markers, displaced and clipped MultiMesh instances, and whole-view fallback when every visible material requires forward lighting.

```powershell
py -3.11 samples/deferred-benchmark/run_mixed_trial.py --exe <candidate-editor.exe> --driver both --output <new-result-directory>
```

Use `--case repeat` with a fresh output directory to exercise four ordinary instances sharing one mesh and material under FSR2. The four cases keep every instance still, move every instance, or move either alternating pair. Each case checks the submitted path and reads the four visible centers from the linear HDR, GBuffer ownership and velocity attachments. Moving centers must have the projected motion vector, while static centers retain the velocity clear value used for camera reprojection.

### Sky lighting and fog

The environment fixture compares pre-tonemap HDR, the polished and rough metal surfaces, sky-only pixels and optional glass against Forward+. It independently changes the reflection source, diffuse environment source, sky orientation, polished roughness, ordinary fog, aerial perspective, fog on sky and depth fog. A newly compiled geometry pipeline can temporarily select Forward+ when changing fog mode; the capture records any observed warmup switch and requires the requested path to resume within three seconds.

```powershell
py -3.11 samples/deferred-benchmark/run_benchmark.py --exe <candidate-editor.exe> --mode both --phase capture --scene environment --lights 1 --size 320x180 --warmup 80 --driver vulkan --radiance-layout array --with-glass
py -3.11 samples/deferred-benchmark/run_benchmark.py --exe <candidate-editor.exe> --mode both --phase capture --scene environment --lights 1 --size 320x180 --warmup 80 --driver d3d12 --radiance-layout 2d --environment-sun
```

Repeat each layout on the other backend to cover the two lighting shader families and both texture layouts.

## SSAO

The SSAO fixture reads linear HDR, AO, depth, normals and material ownership in two independent viewports. It checks first-frame resize recovery, tiny-input and SSR fallback, and repeats each material setting with SSAO on and off. Its per-viewport timestamp is matched to the same capture. The performance runner draws the original single-light scene and the 64-light shadowed terrain at 1080p, with four balanced orderings of Forward+/Deferred and SSAO off/on. Use a new output directory per benchmark and candidate. Run one GPU workload at a time.

```powershell
py -3.11 samples/deferred-benchmark/run_ssao_trial.py --exe bin/deferred-2251-ssao-release/godot.windows.editor.x86_64.exe --driver d3d12 --output E:/bench/ssao-pixels
py -3.11 samples/deferred-benchmark/run_ssao_trial.py --exe bin/deferred-2251-ssao-release/godot.windows.editor.x86_64.exe --driver vulkan --output E:/bench/ssao-pixels
py -3.11 samples/deferred-benchmark/run_ssao_performance.py --exe bin/deferred-2251-ssao-release/godot.windows.editor.x86_64.exe --output E:/bench/ssao-timing
```

The existing terrain, mixed-material, motion and March runners also accept `--ssao`. The March option changes the environment only in the private trial instance. Use `--cpu-phases --require-path` for a separate route and stage diagnostic, and an uninstrumented run for wall-clock timing. [Implementation and local results](../../design-docs/godot-deferred-ssao-results-20261130.md)

For an SSAO quality or sky capture, `run_benchmark.py --phase capture --ssao --ssao-contact-fixture` adds a contact corner to the scene and sets both light influence factors to 1. This makes the SSAO on/off response measurable on the same surfaces in both paths. The standard performance scenes use their original geometry and lighting.

The March runner also accepts `--cpu-phases` for a separate whole-route diagnostic. It enables GPU profiling and reports CPU command-recording time in microseconds and GPU execution time in milliseconds for the same timestamp intervals inside the root viewport. The summaries include the shared opaque interval through motion submission, Deferred preparation, geometry and lighting. Each distinct GPU frame is counted once. This mode uses no image readbacks and runs separately from the uninstrumented paired performance test.

## Reflection probes and SSR

The reflection fixture uses two independent views with different reflected colors. The probe run checks atlas publication, overlap, object masks and slot ownership. SSR captures save the raw ray hit, roughness mip, the weight actually sampled by the material and the linear HDR. The single-slot eviction and temporal lifecycle tests can be run independently. Each command needs a fresh result directory.

```powershell
$exe = "bin/deferred-2251-reflections-atlas/godot.windows.editor.x86_64.exe"
py -3.11 samples/deferred-benchmark/run_reflection_trial.py --exe $exe --output E:/bench/reflection-probes --drivers d3d12 vulkan
py -3.11 samples/deferred-benchmark/run_reflection_trial.py --exe $exe --output E:/bench/probe-eviction --probe-eviction --drivers d3d12 vulkan
py -3.11 samples/deferred-benchmark/run_reflection_trial.py --exe $exe --output E:/bench/probe-resize --probe-resize --drivers d3d12 vulkan
py -3.11 samples/deferred-benchmark/run_reflection_trial.py --exe $exe --output E:/bench/ssr-pixels --effect ssr --ssr-lifecycle --ssr-resolution full half --drivers d3d12 vulkan
py -3.11 samples/deferred-benchmark/run_reflection_trial.py --exe $exe --output E:/bench/ssr-timing --effect ssr --phase timing --ssr-resolution full half --lights 1 64 --rounds 4 --warmup 80 --frames 90
py -3.11 samples/deferred-benchmark/run_combined_reflection_performance.py --exe $exe --output E:/bench/terrain-reflection-timing
py -3.11 samples/deferred-benchmark/run_combined_reflection_performance.py --exe $exe --output E:/bench/terrain-reflection-capture --phase capture
```

The timing runner records GPU time for the entire recorded frame and the measured viewport separately. Its wall-clock interval spans consecutive submissions. The CPU duration of the draw call is stored separately. Add `--ssr-timing-probe` for the cost of SSR with a fixed local probe in both paths. Use March's `--reflections probes|ssr|both` option for private copies of the actual level. [Design and measurements](../../design-docs/godot-deferred-local-reflections-ssr.md)

## Gilded March at its original settings

Point the runner at the directory containing `March.tscn` and the editor being tested. It copies the project and its imported resources into a private temporary directory. Each invocation requires a new output directory.

```powershell
py -3.11 samples/deferred-benchmark/run_march_trial.py --project E:/TuanTuanEngine/Terrain3D-Windows/GildedMarch --exe bin/deferred-2251-v3.1/godot.windows.editor.x86_64.exe --output march-original-capture --capture --require-path --require-upscaler "NVIDIA DLSS SR" --frames 24 --warmup 90
py -3.11 samples/deferred-benchmark/run_march_trial.py --project E:/TuanTuanEngine/Terrain3D-Windows/GildedMarch --exe bin/deferred-2251-v3.1/godot.windows.editor.x86_64.exe --output march-original-timing --rounds 4 --frames 120 --warmup 90 --require-upscaler "NVIDIA DLSS SR"
```

The capture run stores linear HDR, presented images, sampled GBuffer model markers, a short walking sequence and observed GPU routes for four fixed views and one moving view. The original temporal configuration draws eligible moving surfaces in the existing color-plus-velocity pass after Deferred lighting. The captured GBuffer mask describes geometry when the GBuffer was generated. Use `--hide meadow` or `--hide terrain` for an independent visibility differential. Use `--profile taa` for full-resolution native TAA or `--profile spatial` for a spatial control. The offline `compare_march_trials.py <trial-directory> --output <json>` command requires NumPy and Pillow.

For a four-way SSAO comparison, save the native and original captures under `march-capture-{taa,original}-{off,on}` in one directory and run `compare_ssao_captures.py --root <directory> --output <json>` with NumPy and Pillow. The report gives signed linear HDR changes and sampled Deferred model coverage. Optional `repeat-{off,on}` and `repeat-aa-{off,on}` results add known motion samples, capture phase alignment and same-path variation. The default effect cutoff is descriptive. Supply `--threshold` for a cutoff established in repeated controls.

For a fixed-step disocclusion test, run the same project with `--history-clip clear`, `--history-clip occluded` and a second `--history-clip clear --modes forward`, giving each a new output directory. A 128×128 display crop records one frame before a magenta quad disappears and 16 frames after by default. Use --history-frames 64 to extend the observation window. The clear control follows identical timing with the quad hidden throughout. Run `compare_march_history.py <clear> <occluded> <forward-repeat> <output.json>` with NumPy and Pillow. It reports the first frame after which all remaining residuals stay within the measured repeat threshold, as well as frame-to-frame luma RMS over stationary pixels of the unoccluded view.
