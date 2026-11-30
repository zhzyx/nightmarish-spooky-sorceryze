extends SceneTree

const VIEW_NAMES := ["south", "overview", "crossing", "keep", "walk"]
const WARMUP_FRAMES := 45
const SAMPLE_FRAMES := 120
const AUDIT_FRAMES := 24
const WALK_START := Vector3(65.0, 0.0, 349.0)

func _initialize() -> void:
	run.call_deferred()

func set_walk_pose(scene: Node3D, fraction: float) -> void:
	var camera: Camera3D = scene.get_node("Traveler")
	var distance := 16.0 * fraction
	var p := WALK_START + Vector3(distance, 0.0, -distance * 0.38)
	p.y = scene.call("ground", p.x, p.z) + 1.47
	camera.position = p
	camera.look_at(p + Vector3(-4.0 + distance * 0.12, -1.8, -15.0))

func frames(count: int) -> void:
	for i in count:
		await process_frame

func run() -> void:
	var report_path := OS.get_environment("MARCH_TRIAL_REPORT")
	var audit := OS.get_environment("GODOT_GPU_SCENE_VERIFY") == "1"
	var device := RenderingServer.get_rendering_device()
	if device == null or change_scene_to_file("res://March.tscn") != OK:
		quit(2)
		return
	await scene_changed
	var scene: Node3D = current_scene
	var regions: int = scene.get_node("Terrain3D").get("data").get_region_count()
	if regions != 16:
		push_error("Expected 16 terrain regions, found %d" % regions)
		quit(3)
		return
	var viewport := root.get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(viewport, true)
	await frames(60)
	var report := {
		"driver": RenderingServer.get_current_rendering_driver_name(), "renderer": RenderingServer.get_current_rendering_method(),
		"device": device.get_device_name(), "scene": scene.scene_file_path, "regions": regions,
		"mesh_nodes": scene.find_children("*", "MeshInstance3D", true, false).size(),
		"multimesh_nodes": scene.find_children("*", "MultiMeshInstance3D", true, false).size(),
		"width": root.size.x, "height": root.size.y, "scale": root.scaling_3d_scale, "scaling_mode": root.scaling_3d_mode,
		"taa": root.use_taa, "msaa": root.msaa_3d, "vsync": DisplayServer.window_get_vsync_mode(),
		"upscaling": root.get_upscaling_info(), "audit": audit, "views": {},
		"batching": ProjectSettings.get_setting("rendering/renderer/forward_plus/gpu_scene_batching"),
		"culling": ProjectSettings.get_setting("rendering/renderer/forward_plus/gpu_scene_culling"),
		"columns": ["frame_interval_ms", "cpu_viewport_plus_setup_ms", "gpu_viewport_ms", "visible_draws", "shadow_draws", "visible_primitives_estimate"],
	}
	for index in VIEW_NAMES.size():
		var walking: bool = VIEW_NAMES[index] == "walk"
		scene.call("preset", 0 if walking else index)
		if walking:
			set_walk_pose(scene, 0.0)
		await frames(WARMUP_FRAMES)
		var count := AUDIT_FRAMES if audit else SAMPLE_FRAMES
		var rows := []
		if audit:
			print("MARCH_BEGIN ", VIEW_NAMES[index])
		var previous := Time.get_ticks_usec()
		for i in count:
			if walking:
				set_walk_pose(scene, float(i) / (count - 1))
			await process_frame
			var now := Time.get_ticks_usec()
			rows.append([(now - previous) / 1000.0,
				RenderingServer.viewport_get_measured_render_time_cpu(viewport) + RenderingServer.get_frame_setup_time_cpu(),
				RenderingServer.viewport_get_measured_render_time_gpu(viewport),
				root.get_render_info(Viewport.RENDER_INFO_TYPE_VISIBLE, Viewport.RENDER_INFO_DRAW_CALLS_IN_FRAME),
				root.get_render_info(Viewport.RENDER_INFO_TYPE_SHADOW, Viewport.RENDER_INFO_DRAW_CALLS_IN_FRAME),
				root.get_render_info(Viewport.RENDER_INFO_TYPE_VISIBLE, Viewport.RENDER_INFO_PRIMITIVES_IN_FRAME)])
			previous = now
		if audit:
			print("MARCH_END ", VIEW_NAMES[index])
		if OS.get_environment("MARCH_TRIAL_IMAGES") == "1" and index in [1, 2]:
			await RenderingServer.frame_post_draw
			var img := root.get_texture().get_image()
			img.resize(720, 405, Image.INTERPOLATE_LANCZOS)
			if img.save_png(report_path.get_basename() + "-" + VIEW_NAMES[index] + ".png") != OK:
				quit(4)
				return
		report.views[VIEW_NAMES[index]] = rows
	report.upscaling = root.get_upscaling_info()
	var file := FileAccess.open(report_path, FileAccess.WRITE)
	if file == null:
		quit(5)
		return
	file.store_string(JSON.stringify(report))
	file.close()
	print("MARCH_DONE")
	quit()
