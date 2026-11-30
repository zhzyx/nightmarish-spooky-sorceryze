extends SceneTree

# The runner copies the existing linear HDR probe beside this script into a private project copy.
const Benchmark := preload("res://deferred_trial/benchmark.gd")
const VIEWS := ["south", "overview", "crossing", "keep", "walk"]
const WALK_START := Vector3(65, 0, 349)
var device: RenderingDevice
var capture: bool
var cpu_phases: bool
var viewport_begin: String
var viewport_end: String
var last_profile_frame := -1
var destination: String
var probe: Benchmark.HDRProbe
var coverage: CoverageProbe
var reflection_mode: String
var local_probes: Array[ReflectionProbe] = []
var reflection_frames := {}
var last_reflection_frame := -1

func add_local_reflections(scene: Node3D) -> Array:
	var layout: Dictionary = scene.get("recipe")
	var shore := Vector2(float(layout.spawn.x), float(layout.spawn.z)).lerp(Vector2(WALK_START.x, WALK_START.z), 0.5)
	var crossing := Vector2(float(layout.river[4].x), float(layout.river[4].z))
	var keep := Vector2(float(layout.keep.x), float(layout.keep.z))
	var configuration := []
	for site in [
		["SouthSlope", shore, Vector3(140, 72, 140)],
		["OldCrossing", crossing, Vector3(192, 76, 164)],
		["Windcrown", keep, Vector3(168, 112, 156)],
	]:
		var anchor: Vector2 = site[1]
		var size: Vector3 = site[2]
		var node := ReflectionProbe.new()
		node.name = "MarchTrial" + String(site[0])
		node.size = size
		node.update_mode = ReflectionProbe.UPDATE_ONCE
		node.max_distance = size.length()
		node.blend_distance = size.y * 0.18
		node.box_projection = true
		node.ambient_mode = ReflectionProbe.AMBIENT_ENVIRONMENT
		scene.add_child(node)
		var ground_height: float = scene.call("ground", anchor.x, anchor.y)
		node.global_position = Vector3(anchor.x, ground_height + size.y * 0.25, anchor.y)
		local_probes.append(node)
		configuration.append({"name": String(node.name), "center": [node.global_position.x, node.global_position.y, node.global_position.z],
			"size": [size.x, size.y, size.z], "reflection_mask": node.reflection_mask, "capture_distance": node.max_distance})
	return configuration

func observe_reflections() -> void:
	if reflection_mode.is_empty() or not (capture or cpu_phases):
		return
	var frame := device.get_captured_timestamps_frame()
	if frame <= last_reflection_frame:
		return
	last_reflection_frame = frame
	var local := profile()
	var capture_markers := []
	for index in device.get_captured_timestamps_count():
		var marker := device.get_captured_timestamp_name(index)
		if marker == "Forward Reflection Probe Capture" or marker.begins_with("Render ReflectionProbe, Face ") \
				or marker.begins_with("Post-Process ReflectionProbe, Step "):
			capture_markers.append(marker)
	var view_markers := []
	for marker in ["SSR History Warmup", "Process SSR", "SSR Result Ready", "SSR Input Unavailable", "Copy Final Framebuffer (SSIL/SSR)"]:
		if local.has(marker):
			view_markers.append(marker)
	if not capture_markers.is_empty() or not view_markers.is_empty():
		var route := "deferred" if local.has("Deferred Opaque End") else ("forward" if local.has("Forward Opaque") else "unobserved")
		reflection_frames[str(frame)] = {"main_view_route": route, "main_view_markers": view_markers, "probe_capture_markers": capture_markers}

class CoverageProbe extends CompositorEffect:
	var armed := false
	var counts: Array[int] = []
	var samples := PackedByteArray()
	var capture_phase := {}
	var draw_index := 0
	func _render_callback(_stage: int, data: RenderData) -> void:
		draw_index += 1
		if not armed:
			return
		armed = false
		var scene_data := data.get_render_scene_data()
		var projection := scene_data.get_cam_projection()
		var camera := scene_data.get_cam_transform()
		var projection_columns := []
		var camera_columns := []
		for column in [projection.x, projection.y, projection.z, projection.w]:
			projection_columns.append([column.x, column.y, column.z, column.w])
		for column in [camera.basis.x, camera.basis.y, camera.basis.z, camera.origin]:
			camera_columns.append([column.x, column.y, column.z])
		capture_phase = {"post_opaque_draw": draw_index, "engine_drawn": Engine.get_frames_drawn(),
				"jittered_projection": projection_columns, "camera_transform": camera_columns}
		var buffers := data.get_render_scene_buffers() as RenderSceneBuffersRD
		counts = [0, 0, 0, 0]
		samples.clear()
		if buffers == null or not buffers.has_texture(&"deferred_opaque", &"instance"):
			return
		var rd := RenderingServer.get_rendering_device()
		var id := buffers.get_texture(&"deferred_opaque", &"instance")
		var raw := rd.texture_get_data(id, 0)
		var size := buffers.get_internal_size()
		if raw.size() != size.x * size.y * 8:
			counts = [-1, -1, -1, -1]
			return
		# One sample per 4x4 block. The full opacity masks are available in the synthetic fixture.
		for y in range(0, size.y, 4):
			for x in range(0, size.x, 4):
				var model := int(raw[(y * size.x + x) * 8 + 4])
				counts[mini(model, 3)] += 1
				samples.append(model)

func _initialize() -> void:
	run.call_deferred()

func frames(count: int) -> void:
	for i in count:
		await process_frame
		observe_reflections()

func walk_pose(scene: Node3D, fraction: float) -> void:
	var camera: Camera3D = scene.get_node("Traveler")
	var distance := 16.0 * fraction
	var p := WALK_START + Vector3(distance, 0.0, -distance * 0.38)
	p.y = scene.call("ground", p.x, p.z) + 1.47
	camera.position = p
	camera.look_at(p + Vector3(-4.0 + distance * 0.12, -1.8, -15.0))

# CPU values are render-thread command-recording microseconds. GPU values are device nanoseconds.
const PHASE_MARKERS := {
	"prepare_depth": ["Prepare Depth for SSAO/SSIL", "Process SSAO"],
	"ssao": ["Process SSAO", "Pre Opaque Render"],
	"opaque_common": ["Render Opaque Pass", "Process Post Opaque Compositor Effects"],
	"deferred_prepare": ["Deferred Opaque Prepare", "Deferred GBuffer"],
	"deferred_geometry": ["Deferred GBuffer", "Deferred Lighting"],
	"deferred_lighting": ["Deferred Lighting", "Deferred Opaque End"],
	"forward_including_motion": ["Forward Opaque", "Forward Opaque End"],
	"pre_motion_after_lighting": ["Deferred Opaque End", "Render Motion Pass"],
	"motion_to_post_opaque": ["Render Motion Pass", "Process Post Opaque Compositor Effects"],
}

func profile(paired := false) -> Dictionary:
	var stamps := {}
	var inside := false
	for i in device.get_captured_timestamps_count():
		var key := device.get_captured_timestamp_name(i)
		if key == viewport_begin:
			if inside:
				return {}
			inside = true
			continue
		if not inside:
			continue
		if key == viewport_end:
			return stamps
		if key.begins_with("Deferred ") or key in ["Prepare Depth for SSAO/SSIL", "Process SSAO", "Pre Opaque Render", "Forward Opaque", "Forward Opaque End", "Render Opaque Pass",
				"Process Post Opaque Compositor Effects", "Temporal Upscaling", "Render Motion Pass", "TAA",
				"SSR History Warmup", "Process SSR", "SSR Result Ready", "SSR Input Unavailable", "Copy Final Framebuffer (SSIL/SSR)"]:
			var gpu_ns := device.get_captured_timestamp_gpu_time(i)
			if paired:
				stamps[key] = [device.get_captured_timestamp_cpu_time(i), gpu_ns]
			else:
				stamps[key] = gpu_ns
	return {}

func timed_phases() -> Dictionary:
	var frame := device.get_captured_timestamps_frame()
	if frame <= last_profile_frame:
		return {}
	var stamps := profile(true)
	if stamps.is_empty():
		return {}
	last_profile_frame = frame
	var cpu_us := {}
	var gpu_ms := {}
	for name_ in PHASE_MARKERS:
		var limits: Array = PHASE_MARKERS[name_]
		if not stamps.has(limits[0]) or not stamps.has(limits[1]):
			continue
		var first: Array = stamps[limits[0]]
		var last: Array = stamps[limits[1]]
		if last[0] < first[0] or last[1] < first[1]:
			continue
		cpu_us[name_] = last[0] - first[0]
		gpu_ms[name_] = (last[1] - first[1]) / 1000000.0
	var route := "deferred" if stamps.has("Deferred Opaque End") else ("forward" if stamps.has("Forward Opaque") else "unobserved")
	return {"gpu_frame": frame, "route": route, "cpu_us": cpu_us, "gpu_ms": gpu_ms}

func take_sample(name_: String) -> Dictionary:
	var sample := {}
	probe.armed = true
	probe.image = null
	coverage.armed = true
	await RenderingServer.frame_post_draw
	var presented := root.get_texture().get_image()
	if presented == null or presented.save_png(destination.path_join(name_ + ".png")) != OK:
		return {"error": "presented image"}
	# Keep the animation and jitter phases aligned even when GPU readback latency differs.
	await frames(12)
	if probe.image == null:
		return {"error": "HDR: " + str(probe.failure)}
	var file := FileAccess.open(destination.path_join(name_ + ".rgba32f"), FileAccess.WRITE)
	if file == null:
		return {"error": "HDR file"}
	file.store_buffer(probe.image.get_data())
	file.close()
	sample["capture_phase"] = coverage.capture_phase.duplicate(true)
	sample["coverage_at_stride_4"] = coverage.counts.duplicate()
	if not coverage.samples.is_empty():
		var mask_file := FileAccess.open(destination.path_join(name_ + ".mask"), FileAccess.WRITE)
		mask_file.store_buffer(coverage.samples)
		mask_file.close()
	sample["size"] = [probe.image.get_width(), probe.image.get_height()]
	sample["markers"] = profile().keys()
	return sample

func capture_mask_state() -> Image:
	probe.image = null
	probe.armed = true
	await RenderingServer.frame_post_draw
	await frames(12)
	return probe.image

func capture_probe_masks(tag: String, visible: Image) -> Dictionary:
	if visible == null:
		return {"error": "Missing visible reflection HDR"}
	var masks: Array[int] = []
	for local_probe in local_probes:
		masks.append(local_probe.reflection_mask)
		local_probe.reflection_mask = 0
	await frames(64)
	var masked := await capture_mask_state()
	for index in local_probes.size():
		local_probes[index].reflection_mask = masks[index]
	await frames(64)
	var restored := await capture_mask_state()
	if masked == null or restored == null:
		return {"error": "Probe control HDR readback failed: " + probe.failure}
	for state in [["masked", masked], ["restored", restored]]:
		var filename := "%s-probes-%s.rgba32f" % [tag, state[0]]
		var file := FileAccess.open(destination.path_join(filename), FileAccess.WRITE)
		if file == null:
			return {"error": "Cannot write probe control HDR"}
		var image: Image = state[1]
		file.store_buffer(image.get_data())
		file.close()
	var used_samples := 0
	var stable_samples := 0
	var peak := 0.0
	for y in range(0, visible.get_height(), 4):
		for x in range(0, visible.get_width(), 4):
			var on := visible.get_pixel(x, y)
			var off := masked.get_pixel(x, y)
			var repeat := restored.get_pixel(x, y)
			var noise := maxf(absf(on.r - repeat.r), maxf(absf(on.g - repeat.g), absf(on.b - repeat.b)))
			if noise > 0.001:
				continue
			stable_samples += 1
			var effect := maxf(absf(on.r - off.r), maxf(absf(on.g - off.g), absf(on.b - off.b)))
			if effect > maxf(0.001, noise * 4.0):
				used_samples += 1
				peak = maxf(peak, effect)
	return {"stable_samples": stable_samples, "probe_effect_samples": used_samples, "peak_abs_rgb": peak,
		"stride": 4, "linear_rgb_minimum": 0.001}

func capture_history_clip(camera: Camera3D, covered: bool, reveal_frames: int) -> Dictionary:
	var blocker := MeshInstance3D.new()
	var quad := QuadMesh.new()
	quad.size = Vector2(0.34, 0.34)
	var material := StandardMaterial3D.new()
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.albedo_color = Color(1.0, 0.0, 1.0)
	quad.material = material
	blocker.mesh = quad
	blocker.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	blocker.visible = covered
	camera.add_child(blocker)
	blocker.position = Vector3(0, 0, -2)
	await frames(60)
	var rect := Rect2i(root.size / 2 - Vector2i(64, 64), Vector2i(128, 128))
	for index in (reveal_frames + 1):
		if index == 1:
			blocker.hide()
		await process_frame
		await RenderingServer.frame_post_draw
		var image := root.get_texture().get_image()
		if image == null or image.get_region(rect).save_png(destination.path_join("reveal-%02d.png" % index)) != OK:
			return {"error": "history clip readback"}
	blocker.queue_free()
	# Synchronous pixel reads can consume the last completed timestamp packet.
	await frames(16)
	return {"covered": covered, "frames_after_reveal": reveal_frames, "crop_origin": [rect.position.x, rect.position.y],
			"crop_size": [128, 128], "markers": profile().keys()}

func run() -> void:
	destination = OS.get_environment("MARCH_DEFERRED_OUT")
	capture = OS.get_environment("MARCH_DEFERRED_CAPTURE") == "1"
	cpu_phases = OS.get_environment("MARCH_DEFERRED_CPU_PHASES") == "1"
	reflection_mode = OS.get_environment("MARCH_DEFERRED_REFLECTIONS")
	var warmup := int(OS.get_environment("MARCH_DEFERRED_WARMUP"))
	var count := int(OS.get_environment("MARCH_DEFERRED_FRAMES"))
	device = RenderingServer.get_rendering_device()
	if device == null or change_scene_to_file("res://March.tscn") != OK:
		quit(2)
		return
	await scene_changed
	var scene: Node3D = current_scene
	var scene_environment: Environment = scene.get_node("SkyAndMist").environment
	var reflection_configuration := []
	if not reflection_mode.is_empty():
		scene_environment.ssr_enabled = reflection_mode in ["ssr", "both"]
		if reflection_mode in ["probes", "both"]:
			reflection_configuration = add_local_reflections(scene)
	if OS.get_environment("MARCH_DEFERRED_SSAO") == "1":
		scene_environment.ssao_enabled = true
	var hidden := OS.get_environment("MARCH_DEFERRED_HIDE")
	if hidden == "terrain":
		scene.get_node("Terrain3D").hide()
	elif hidden == "meadow":
		scene.get_node("WindMeadow").hide()
	var view := root.get_viewport_rid()
	viewport_begin = "vp_begin_%d" % view.get_id()
	viewport_end = "vp_end_%d" % view.get_id()
	RenderingServer.viewport_set_measure_render_time(view, true)
	if capture:
		probe = Benchmark.HDRProbe.new()
		probe.effect_callback_type = CompositorEffect.EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
		coverage = CoverageProbe.new()
		coverage.effect_callback_type = CompositorEffect.EFFECT_CALLBACK_TYPE_POST_OPAQUE
		var compositor := Compositor.new()
		compositor.compositor_effects = [coverage, probe]
		scene.get_node("SkyAndMist").compositor = compositor
	await frames(90)
	var report := {"driver": RenderingServer.get_current_rendering_driver_name(), "device": device.get_device_name(),
		"requested": ProjectSettings.get_setting("rendering/renderer/forward_plus/opaque_shading"),
		"scale": root.scaling_3d_scale, "size": [root.size.x, root.size.y], "views": {}, "captures": {},
		"hidden": hidden, "ssao": scene_environment.ssao_enabled, "regions": scene.get_node("Terrain3D").get("data").get_region_count()}
	if not reflection_mode.is_empty():
		report["reflections"] = {"requested": reflection_mode, "ssr_environment_enabled": scene_environment.ssr_enabled,
			"local_probe_configuration": reflection_configuration, "observed_frames": reflection_frames, "probe_controls": {}}
	var history_clip := OS.get_environment("MARCH_DEFERRED_HISTORY_CLIP")
	if not history_clip.is_empty():
		scene.call("preset", 0)
		await frames(warmup)
		report["history_clip"] = await capture_history_clip(scene.get_node("Traveler"), history_clip == "occluded",
				int(OS.get_environment("MARCH_DEFERRED_HISTORY_FRAMES")))
	for index in (VIEWS.size() if history_clip.is_empty() else 0):
		var key: String = VIEWS[index]
		scene.call("preset", 0 if key == "walk" else index)
		if key == "walk":
			walk_pose(scene, 0)
		await frames(warmup)
		var times := []
		var routes := {}
		var phases := []
		var recording_phases := []
		var previous := Time.get_ticks_usec()
		for i in count:
			if key == "walk":
				walk_pose(scene, float(i) / maxi(count - 1, 1))
			await process_frame
			observe_reflections()
			var now := Time.get_ticks_usec()
			times.append([(now - previous) / 1000.0,
				RenderingServer.viewport_get_measured_render_time_cpu(view) + RenderingServer.get_frame_setup_time_cpu(),
				RenderingServer.viewport_get_measured_render_time_gpu(view)])
			previous = now
			if cpu_phases:
				var stage_sample := timed_phases()
				if not stage_sample.is_empty():
					recording_phases.append(stage_sample)
					routes[stage_sample.route] = int(routes.get(stage_sample.route, 0)) + 1
			if capture:
				var names := profile()
				var route := "deferred" if names.has("Deferred Opaque End") else ("forward" if names.has("Forward Opaque") else "unobserved")
				routes[route] = int(routes.get(route, 0)) + 1
				if names.has("Deferred Lighting") and names.has("Deferred GBuffer") and names.has("Deferred Opaque End"):
					phases.append([(names["Deferred Lighting"] - names["Deferred GBuffer"]) / 1000000.0,
						(names["Deferred Opaque End"] - names["Deferred Lighting"]) / 1000000.0])
				if key == "walk" and i in [1, 2, 3]:
					await RenderingServer.frame_post_draw
					var image := root.get_texture().get_image()
					if image == null or image.save_png(destination.path_join("motion-%02d.png" % i)) != OK:
						quit(6)
						return
				if i == count - 1:
					var tag := key + "-" + str(i)
					report.captures[tag] = await take_sample(tag)
					if not local_probes.is_empty() and not report.captures[tag].has("error"):
						report.reflections.probe_controls[tag] = await capture_probe_masks(tag, probe.image)
		report.views[key] = {"samples": times, "paths": routes, "gbuffer_lighting_ms": phases}
		if cpu_phases:
			report.views[key]["phase_samples"] = recording_phases
	report["upscaling"] = root.get_upscaling_info()
	var file := FileAccess.open(destination.path_join("trial.json"), FileAccess.WRITE)
	file.store_string(JSON.stringify(report))
	file.close()
	if capture:
		probe.release_rd()
	print("MARCH_DEFERRED_DONE ", report.upscaling)
	quit()
