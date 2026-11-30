extends "res://benchmark.gd"
## Compare deterministic opaque ownership with equal and unequal depths.
## DEFERRED_BENCHMARK_OUTPUT selects the per-path results directory.
## MIXED_FORWARD_REFERENCE points at its same-backend Forward+ counterpart.

class OwnershipProbe extends CompositorEffect:
	var armed := false
	var counts := {}
	var center := -1
	var model_bytes := PackedByteArray()
	var projection_offset := Vector2.ZERO

	func _render_callback(_stage: int, data: RenderData) -> void:
		if not armed:
			return
		armed = false
		counts = {}
		center = -1
		model_bytes.clear()
		var projection := data.get_render_scene_data().get_cam_projection()
		projection_offset = Vector2(projection.w.x, projection.w.y)
		var buffers := data.get_render_scene_buffers() as RenderSceneBuffersRD
		if not buffers.has_texture(&"deferred_opaque", &"instance"):
			return
		var size := buffers.get_internal_size()
		var device := RenderingServer.get_rendering_device()
		device.texture_get_data_async(buffers.get_texture(&"deferred_opaque", &"instance"), 0, _received.bind(size))

	func _received(bytes: PackedByteArray, size: Vector2i) -> void:
		if bytes.size() != size.x * size.y * 8:
			return
		model_bytes.resize(size.x * size.y)
		for i in size.x * size.y:
			var model := bytes.decode_u32(i * 8 + 4) & 255
			model_bytes[i] = model
			counts[model] = int(counts.get(model, 0)) + 1
		center = model_bytes[(size.y >> 1) * size.x + (size.x >> 1)]

var ownership := OwnershipProbe.new()
var red := StandardMaterial3D.new()
var blue := ShaderMaterial.new()
var blue_instances := MultiMesh.new()
var center_mesh: MeshInstance3D
var anchor_mesh: MeshInstance3D
var ssao := OS.get_environment("MIXED_SSAO") == "1"

func has_ssao_sequence(markers: Dictionary) -> bool:
	return valid_sequence(markers, ["Prepare Depth for SSAO/SSIL", "Process SSAO", "Pre Opaque Render"])

func run() -> void:
	rd = RenderingServer.get_rendering_device()
	output = OS.get_environment("DEFERRED_BENCHMARK_OUTPUT")
	var reference := OS.get_environment("MIXED_FORWARD_REFERENCE")
	var requested := int(ProjectSettings.get_setting("rendering/renderer/forward_plus/opaque_shading", 0))
	if rd == null or output.is_empty() or (requested == 1 and reference.is_empty()):
		fail("Missing GPU, results directory or Forward+ reference")
		return
	if DirAccess.make_dir_recursive_absolute(output) != OK:
		fail("Cannot create results directory")
		return
	RenderingServer.set_render_loop_enabled(false)
	build_mixed_scene()
	await get_tree().process_frame
	var rows := {}
	var passed := true
	for state in ["standard_front", "prelit_front", "coplanar_standard_last", "coplanar_prelit_last", "all_prelit"]:
		center_mesh.visible = state != "all_prelit"
		anchor_mesh.visible = center_mesh.visible
		var height := -0.2 if state == "standard_front" else (0.2 if state == "prelit_front" else 0.0)
		blue_instances.set_instance_transform(0, Transform3D(Basis.IDENTITY, Vector3(0, 0, height)))
		red.render_priority = 10 if state == "coplanar_standard_last" else -10
		var expected_model := 1 if state in ["standard_front", "coplanar_standard_last"] else 2
		var expected_path := "deferred" if requested == 1 and state != "all_prelit" else "forward"
		# D3D12 can compile a new material PSO asynchronously across many short frames.
		var deadline := Time.get_ticks_msec() + 30000
		var warm_draws := 0
		var consecutive := 0
		while (warm_draws < 24 or consecutive < 8) and Time.get_ticks_msec() < deadline:
			if warm_draws % 4 == 0:
				await get_tree().process_frame
			var sample := draw_frame()
			warm_draws += 1
			if not sample.is_empty():
				consecutive = consecutive + 1 if sample.path == expected_path else 0
		ownership.armed = true
		var capture := await capture_hdr()
		if capture.has("failure"):
			fail(str(capture.failure))
			return
		var image: Image = capture.image
		var center := image.get_pixel(viewport.size.x >> 1, viewport.size.y >> 1)
		var winner := 1 if center.r > center.b else 2
		var row := {"path": capture.frame.path, "expected": expected_model, "winner": winner,
			"warm_submissions": warm_draws, "center": [center.r, center.g, center.b, center.a], "markers": capture.frame.marker_start_ns}
		var has_ssao_markers := has_ssao_sequence(capture.frame.marker_start_ns)
		row["ssao_markers"] = has_ssao_markers
		var correct: bool = str(capture.frame.path) == expected_path and winner == expected_model and has_ssao_markers == ssao
		if expected_path == "deferred":
			for pending in 24:
				if ownership.center >= 0:
					break
				await get_tree().process_frame
				draw_frame()
			row["center_model"] = ownership.center
			row["model_pixel_counts"] = ownership.counts.duplicate()
			correct = correct and ownership.center == expected_model and ownership.counts.has(1) and ownership.counts.has(2)
			correct = correct and capture.frame.marker_start_ns.has("Deferred Forward Material")
		var filename: String = state + ".rgba32f"
		var file := FileAccess.open(output.path_join(filename), FileAccess.WRITE)
		if file == null:
			fail("Cannot write " + filename)
			return
		file.store_buffer(image.get_data())
		file.close()
		if requested == 1:
			var bytes := FileAccess.get_file_as_bytes(reference.path_join(filename))
			if bytes.size() != viewport.size.x * viewport.size.y * 16:
				fail("Incomplete Forward+ reference for " + state)
				return
			var other := Image.create_from_data(viewport.size.x, viewport.size.y, false, Image.FORMAT_RGBAF, bytes)
			var max_rgb := 0.0
			var max_alpha := 0.0
			for y in viewport.size.y:
				for x in viewport.size.x:
					var a := image.get_pixel(x, y)
					var b := other.get_pixel(x, y)
					max_rgb = maxf(max_rgb, maxf(absf(a.r - b.r), maxf(absf(a.g - b.g), absf(a.b - b.b))))
					max_alpha = maxf(max_alpha, absf(a.a - b.a))
			row["max_abs_rgb"] = max_rgb
			row["max_abs_alpha"] = max_alpha
			correct = correct and max_rgb < 0.005 and max_alpha == 0.0
		row["ok"] = correct
		rows[state] = row
		passed = passed and correct
	write_json("mixed.json", {"ok": passed, "driver": RenderingServer.get_current_rendering_driver_name(),
		"gpu": rd.get_device_name(), "requested": requested, "ssao": ssao, "size": [viewport.size.x, viewport.size.y], "checks": rows})
	probe.release_rd()
	get_tree().quit(0 if passed else 1)

func build_mixed_scene() -> void:
	viewport = SubViewport.new()
	viewport.own_world_3d = true
	viewport.size = Vector2i(160, 96)
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	add_child(viewport)
	var rid := viewport.get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(rid, true)
	begin_marker = "vp_begin_%d" % rid.get_id()
	end_marker = "vp_end_%d" % rid.get_id()
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	world.environment.ambient_light_color = Color.WHITE
	world.environment.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	world.environment.ssao_enabled = ssao
	world.environment.ssao_radius = 0.7
	world.environment.ssao_intensity = 1.5
	probe = HDRProbe.new()
	ownership.effect_callback_type = CompositorEffect.EFFECT_CALLBACK_TYPE_POST_OPAQUE
	probe.effect_callback_type = CompositorEffect.EFFECT_CALLBACK_TYPE_POST_OPAQUE
	world.compositor = Compositor.new()
	world.compositor.compositor_effects = [ownership, probe]
	viewport.add_child(world)
	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = 2.4
	camera.position.z = 3.0
	viewport.add_child(camera)
	camera.make_current()
	var sun := DirectionalLight3D.new()
	sun.light_energy = 0.25
	viewport.add_child(sun)
	var tile := QuadMesh.new()
	tile.size = Vector2(0.9, 0.9)
	red.albedo_color = Color(0.9, 0.12, 0.035)
	center_mesh = add_mesh(tile, Vector3.ZERO, red)
	anchor_mesh = add_mesh(tile, Vector3(-1.2, 0, 0), red)
	var shader := Shader.new()
	shader.code = """shader_type spatial;
render_mode diffuse_burley, specular_schlick_ggx;
void vertex() { VERTEX.x += UV.y * 0.08; }
void fragment() {
	if (UV.x < 0.27 && UV.y < 0.28) { discard; }
	ALBEDO = vec3(0.04, 0.18, 0.8);
}
void light() { DIFFUSE_LIGHT += max(dot(NORMAL, LIGHT), 0.0) * LIGHT_COLOR * ATTENUATION / PI; }"""
	blue.shader = shader
	blue_instances.transform_format = MultiMesh.TRANSFORM_3D
	blue_instances.mesh = tile
	blue_instances.instance_count = 2
	blue_instances.set_instance_transform(0, Transform3D.IDENTITY)
	blue_instances.set_instance_transform(1, Transform3D(Basis.IDENTITY, Vector3(1.17, 0, 0)))
	var multimesh := MultiMeshInstance3D.new()
	multimesh.multimesh = blue_instances
	multimesh.material_override = blue
	viewport.add_child(multimesh)
