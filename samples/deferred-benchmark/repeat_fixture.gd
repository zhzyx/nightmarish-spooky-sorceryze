extends "res://mixed_fixture.gd"
## Adjacent ordinary MeshInstances share a mesh and material. Moving cohort members
## must contribute color and motion in the upscaler's pass, while static ones write GBuffer.

const POSITIONS := [-1.5, -0.7, 0.1, 0.9]
const OFFSET := 0.18
const WARM_SUBMISSIONS := 240
const CASE_SUBMISSIONS := 64
const STATIONARY_SUBMISSIONS := 12
const MOTION_MASKS := [0, 15, 5, 10]

func run() -> void:
	rd = RenderingServer.get_rendering_device()
	output = OS.get_environment("DEFERRED_BENCHMARK_OUTPUT")
	var requested := int(ProjectSettings.get_setting("rendering/renderer/forward_plus/opaque_shading", 0))
	if rd == null or output.is_empty():
		fail("Missing GPU or results directory")
		return
	RenderingServer.set_render_loop_enabled(false)
	build_mixed_scene()
	center_mesh.visible = false
	anchor_mesh.position = Vector3(1.5, 0.7, 0)
	blue_instances.visible_instance_count = 0
	viewport.scaling_3d_mode = Viewport.SCALING_3D_MODE_FSR2
	viewport.scaling_3d_scale = 0.75
	var world: WorldEnvironment = viewport.find_children("*", "WorldEnvironment", false, false)[0]
	var velocity := HDRProbe.new()
	velocity.read_velocity = true
	velocity.effect_callback_type = CompositorEffect.EFFECT_CALLBACK_TYPE_POST_OPAQUE
	world.compositor.compositor_effects = [ownership, velocity, probe]
	var shared_mesh := QuadMesh.new()
	shared_mesh.size = Vector2(0.46, 0.5)
	var cohort: Array[MeshInstance3D] = []
	for x in POSITIONS:
		cohort.append(add_mesh(shared_mesh, Vector3(x, 0, 0), red))
	# Put a static ledge just beyond each receiver's top edge. The cohort stays
	# unobstructed at its motion sample points while the ledge can occlude it.
	var ledge := BoxMesh.new()
	ledge.size = Vector3(0.64, 0.08, 0.18)
	for x in POSITIONS:
		add_mesh(ledge, Vector3(x + OFFSET / 2.0, 0.31, 0.07), red)
	var expected_path := "deferred" if requested == 1 else "forward"
	var ready := 0
	while submissions < WARM_SUBMISSIONS:
		await get_tree().process_frame
		var warm := draw_frame()
		if not warm.is_empty():
			ready = ready + 1 if warm.path == expected_path else 0
	if ready < 8:
		fail("Requested path did not stabilize within the fixed warmup")
		return
	var rows := {}
	var passed := true
	for case_index in MOTION_MASKS.size():
		var mask: int = MOTION_MASKS[case_index]
		var target_serial := WARM_SUBMISSIONS + CASE_SUBMISSIONS * case_index + STATIONARY_SUBMISSIONS
		var reset_serial := target_serial - STATIONARY_SUBMISSIONS
		while submissions < reset_serial:
			await get_tree().process_frame
			draw_frame()
		if submissions != reset_serial:
			fail("Previous readback overran the next fixed motion case")
			return
		for i in cohort.size():
			cohort[i].position.x = POSITIONS[i]
			cohort[i].force_update_transform()
		while submissions < target_serial:
			await get_tree().process_frame
			draw_frame()
		for i in cohort.size():
			if mask & (1 << i):
				cohort[i].position.x += OFFSET
				cohort[i].force_update_transform()
		ownership.armed = true
		velocity.armed = true
		velocity.image = null
		var captured := await capture_hdr()
		if captured.has("failure") or not velocity.failure.is_empty():
			fail(str(captured.get("failure", velocity.failure)))
			return
		for i in 16:
			if velocity.image != null and (not requested or ownership.center >= 0):
				break
			await get_tree().process_frame
			draw_frame()
		if velocity.image == null:
			fail("Missing velocity image")
			return
		var colors: Image = captured.image
		var markers: Dictionary = captured.frame.marker_start_ns
		var has_ssao_markers := has_ssao_sequence(markers)
		var correct: bool = captured.frame.path == expected_path and int(captured.frame.submit_serial) == target_serial and not ownership.armed \
			and markers.has("Temporal Upscaling") and markers.has("Render Motion Pass") == (mask != 0) and has_ssao_markers == ssao
		var samples := []
		for i in cohort.size():
			var screen := viewport.get_camera_3d().unproject_position(cohort[i].global_position)
			var pixel := Vector2i(screen * Vector2(colors.get_size()) / Vector2(viewport.size))
			var color := colors.get_pixelv(pixel)
			var motion := velocity.image.get_pixelv(pixel)
			var moving: bool = (mask & (1 << i)) != 0
			var model := -1
			if requested and not ownership.model_bytes.is_empty():
				model = ownership.model_bytes[pixel.y * colors.get_width() + pixel.x]
			var has_color := color.r > 0.1 and color.r > 2.0 * color.b
			# Motion is in UVs. The temporal upscaler reconstructs static velocity from
			# depth where the original dynamic-motion attachment keeps its clear value.
			var expected_velocity := Vector2(-OFFSET / (2.4 * viewport.size.aspect()), 0) if moving else Vector2(-1, -1)
			correct = correct and has_color and Vector2(motion.r, motion.g).distance_to(expected_velocity) < 0.002
			if requested:
				correct = correct and model == (0 if moving else 1)
			samples.append({"pixel": [pixel.x, pixel.y], "model": model, "color": [color.r, color.g, color.b],
				"velocity": [motion.r, motion.g], "moving": moving})
		rows[str(mask)] = {"ok": correct, "path": captured.frame.path, "markers": markers, "ssao_markers": has_ssao_markers,
			"submit_serial": int(captured.frame.submit_serial), "target_submit_serial": target_serial,
			"stationary_submissions": STATIONARY_SUBMISSIONS,
			"projection_offset_ndc": [ownership.projection_offset.x, ownership.projection_offset.y],
			"internal_size": [colors.get_width(), colors.get_height()], "samples": samples}
		var file := FileAccess.open(output.path_join("motion-%02d.rgba32f" % mask), FileAccess.WRITE)
		if file == null:
			fail("Cannot write captured motion colors")
			return
		file.store_buffer(colors.get_data())
		file.close()
		passed = passed and correct
	write_json("repeat.json", {"ok": passed, "requested": requested, "driver": RenderingServer.get_current_rendering_driver_name(),
		"gpu": rd.get_device_name(), "ssao": ssao, "warm_submissions": WARM_SUBMISSIONS, "cases_by_motion_bitmask": rows})
	probe.release_rd()
	velocity.release_rd()
	get_tree().quit(0 if passed else 1)
