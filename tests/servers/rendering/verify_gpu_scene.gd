extends SceneTree
## Main-window Forward+ fixture. Run with verify_gpu_scene.py.

func _initialize() -> void:
	run.call_deferred()

func make_material(shader_body: String) -> ShaderMaterial:
	var shader := Shader.new()
	shader.code = "shader_type spatial; render_mode unshaded; " + shader_body
	var material := ShaderMaterial.new()
	material.shader = shader
	return material

func make_mesh(offsets: Array, material: Material, size := Vector3(0.65, 0.65, 0.25)) -> ArrayMesh:
	var box := BoxMesh.new()
	box.size = size
	var mesh := ArrayMesh.new()
	for offset: float in offsets:
		var arrays := box.surface_get_arrays(0)
		var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		for i in vertices.size():
			vertices[i].x += offset
		arrays[Mesh.ARRAY_VERTEX] = vertices
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
		mesh.surface_set_material(mesh.get_surface_count() - 1, material)
	return mesh

func place(mesh: Mesh, position: Vector3) -> MeshInstance3D:
	var node := MeshInstance3D.new()
	node.mesh = mesh
	node.position = position
	node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	root.add_child(node)
	return node

func benchmark(scenario: String, device: RenderingDevice) -> void:
	var offsets := [-8.0, 8.0] if scenario == "partial" else [0.0]
	var mesh := make_mesh(offsets, make_material("void fragment() { ALBEDO = vec3(0.4, 0.7, 1); }"), Vector3(0.1, 0.065, 0.05))
	for row in 100:
		for col in 100:
			var x := lerpf(-7.5, 7.5, col / 99.0)
			var y := lerpf(-4.5, 4.5, row / 99.0)
			place(mesh, Vector3(x, y, -4.0 - 0.05 * row))
	if OS.get_environment("GODOT_GPU_SCENE_VERIFY") == "1":
		# A separate, untimed process proves these exact large scenes use the new route.
		for frame in 20:
			await process_frame
		var audit := FileAccess.open(OS.get_environment("GPU_SCENE_REPORT"), FileAccess.WRITE)
		if audit == null:
			quit(4)
			return
		audit.store_string(JSON.stringify({"driver": RenderingServer.get_current_rendering_driver_name(), "method": RenderingServer.get_current_rendering_method(), "scenario": scenario, "nodes": 10000}))
		audit.close()
		quit()
		return
	var viewport := root.get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(viewport, true)
	for frame in 90:
		await process_frame
	var samples := []
	var previous := Time.get_ticks_usec()
	for frame in 180:
		await process_frame
		var now := Time.get_ticks_usec()
		var cpu := RenderingServer.viewport_get_measured_render_time_cpu(viewport) + RenderingServer.get_frame_setup_time_cpu()
		var gpu := RenderingServer.viewport_get_measured_render_time_gpu(viewport)
		samples.append([cpu, gpu, (now - previous) / 1000.0])
		previous = now
	var file := FileAccess.open(OS.get_environment("GPU_SCENE_REPORT"), FileAccess.WRITE)
	if file == null:
		quit(4)
		return
	file.store_string(JSON.stringify({
		"gpu": device.get_device_name(), "driver": RenderingServer.get_current_rendering_driver_name(),
		"method": RenderingServer.get_current_rendering_method(), "scenario": scenario,
		"nodes": 10000, "warmup_frames": 90, "columns_ms": ["cpu_render", "gpu_viewport", "frame_interval"],
		"samples": samples,
	}))
	file.close()
	quit()

func test_exposed_bounds(camera: Camera3D, device: RenderingDevice) -> void:
	var mesh := make_mesh([8.0, -1.0], make_material("void fragment() { ALBEDO = vec3(1,0,1); }"))
	mesh.surface_set_material(1, make_material("void fragment() { ALBEDO = vec3(0,1,1); }"))
	place(mesh, Vector3(0, 0, -8))
	for frame in 15:
		await process_frame
	RenderingServer.force_draw(true)
	RenderingServer.force_sync()
	var target := Vector2i(camera.unproject_position(Vector3(1, 0, -8)))
	var anchor := Vector2i(camera.unproject_position(Vector3(-1, 0, -8)))
	var before := root.get_texture().get_image()
	var before_color := before.get_pixelv(target).to_html(false)
	var original: PackedVector3Array = mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
	for i in original.size():
		original[i].x -= 7.0
	var data := original.to_byte_array()
	var vertex_buffer := RenderingServer.mesh_surface_get_vertex_buffer_rd_rid(mesh.get_rid(), 0)
	if not vertex_buffer.is_valid():
		quit(5)
		return
	var updated := [ERR_CANT_CREATE]
	RenderingServer.call_on_render_thread(func():
		updated[0] = device.buffer_update(vertex_buffer, 0, data.size(), data))
	RenderingServer.force_sync()
	for frame in 12:
		await process_frame
	RenderingServer.force_draw(true)
	RenderingServer.force_sync()
	var after := root.get_texture().get_image()
	var path := OS.get_environment("GPU_SCENE_REPORT")
	var file := FileAccess.open(path, FileAccess.WRITE)
	if after.save_png(path + ".png") != OK or file == null:
		quit(4)
		return
	file.store_string(JSON.stringify({
		"driver": RenderingServer.get_current_rendering_driver_name(), "method": RenderingServer.get_current_rendering_method(),
		"gpu": device.get_device_name(), "update_status": updated[0], "before": before_color,
		"after": after.get_pixelv(target).to_html(false), "anchor": after.get_pixelv(anchor).to_html(false),
	}))
	file.close()
	quit()

func test_mesh_lod(camera: Camera3D, device: RenderingDevice) -> void:
	camera.set_perspective(65, 0.1, 40)
	root.mesh_lod_threshold = 4.0
	# The base quad (six indices) and LOD triangle (three) occupy disjoint halves.
	var vertices := PackedVector3Array([
		Vector3(-1.1, -0.45, 0), Vector3(-1.1, 0.45, 0), Vector3(-0.2, 0.45, 0), Vector3(-0.2, -0.45, 0),
		Vector3(0.15, -0.45, 0), Vector3(0.65, 0.55, 0), Vector3(1.15, -0.45, 0),
	])
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = vertices
	arrays[Mesh.ARRAY_INDEX] = PackedInt32Array([0, 1, 2, 0, 2, 3])
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, [], {0.09: PackedInt32Array([4, 5, 6])})
	mesh.surface_set_material(0, make_material("void fragment() { ALBEDO = vec3(1); }"))
	var near_pos := Vector3(-1, 0, -4)
	var far_pos := Vector3(3, 0, -16)
	var mirrored_pos := Vector3(3, 3, -16)
	var green_pos := Vector3(3, -3, -16)
	place(mesh, near_pos)
	place(mesh, far_pos)
	place(mesh, mirrored_pos).scale.x = -1.0
	place(mesh, green_pos).material_override = make_material("void fragment() { ALBEDO = vec3(0,1,0); }")
	for frame in 30:
		await process_frame
	RenderingServer.force_draw(true)
	RenderingServer.force_sync()
	var image := root.get_texture().get_image()
	var probes := {}
	for test in [["near", near_pos, 1.0], ["far", far_pos, 1.0], ["mirrored", mirrored_pos, -1.0], ["material", green_pos, 1.0]]:
		for side in [["base", -0.65], ["lod", 0.65]]:
			var world_pos: Vector3 = test[1] + Vector3(float(test[2]) * float(side[1]), 0, 0)
			var pixel := Vector2i(camera.unproject_position(world_pos))
			probes["%s_%s" % [test[0], side[0]]] = image.get_pixelv(pixel).to_html(false)
	var path := OS.get_environment("GPU_SCENE_REPORT")
	var file := FileAccess.open(path, FileAccess.WRITE)
	if image.save_png(path + ".png") != OK or file == null:
		quit(4)
		return
	file.store_string(JSON.stringify({
		"driver": RenderingServer.get_current_rendering_driver_name(), "method": RenderingServer.get_current_rendering_method(),
		"gpu": device.get_device_name(), "base_indices": mesh.surface_get_array_index_len(0), "lod_indices": 3,
		"primitive_count": root.get_render_info(Viewport.RENDER_INFO_TYPE_VISIBLE, Viewport.RENDER_INFO_PRIMITIVES_IN_FRAME),
		"probes": probes,
	}, "  "))
	file.close()
	quit()

func run() -> void:
	var device := RenderingServer.get_rendering_device()
	if device == null:
		quit(2)
		return
	var camera := Camera3D.new()
	camera.set_orthogonal(10, 0.1, 40)
	root.add_child(camera)
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.background_color = Color.BLACK
	root.add_child(world)
	if OS.get_environment("GPU_SCENE_LOD") == "1":
		await test_mesh_lod(camera, device)
		return
	if OS.get_environment("GPU_SCENE_EXPOSED_BOUNDS") == "1":
		await test_exposed_bounds(camera, device)
		return
	var scenario := OS.get_environment("GPU_SCENE_BENCHMARK")
	if not scenario.is_empty():
		await benchmark(scenario, device)
		return
	# The same geometry at either side of a depth-layer boundary.
	var red := make_mesh([0.0], make_material("void fragment() { ALBEDO = vec3(1,0,0); }"))
	place(red, Vector3(-2, 2, -4))
	place(red, Vector3(2, 2, -6))
	# All three aggregate mesh AABBs intersect. Two of six individual surfaces are outside.
	var green := make_mesh([-4.0, 4.0], make_material("varying flat int original_id; void vertex() { original_id = INSTANCE_ID; } void fragment() { ALBEDO = vec3(0, 0.4 + 0.25 * float(original_id), 0); }"))
	for x: float in [-2.0, 0.0, 2.0]:
		place(green, Vector3(x, 0, -8))
	# Two repeat members at one depth and another original run at a different depth.
	var ids := make_mesh([0.0], make_material("varying flat int original_id; void vertex() { original_id = INSTANCE_ID; } void fragment() { ALBEDO = original_id == 0 ? vec3(0,0,1) : vec3(1,1,0); }"))
	place(ids, Vector3(-3, -2, -8))
	place(ids, Vector3(0, -2, -8))
	place(ids, Vector3(3, -2, -12))
	for i in 30:
		await process_frame
	RenderingServer.force_draw(true)
	RenderingServer.force_sync()
	var image := root.get_texture().get_image()
	if image == null or image.is_empty():
		quit(3)
		return
	var colors := {}
	for y: float in [2.0, 0.0, -2.0]:
		var xs := [-2.0, 2.0] if y == 2.0 else ([-4.0, -2.0, 2.0, 4.0] if y == 0.0 else [-3.0, 0.0, 3.0])
		for x: float in xs:
			var pixel := Vector2i(camera.unproject_position(Vector3(x, y, -8)))
			colors["%s,%s" % [x,y]] = image.get_pixelv(pixel).to_html(false)
	var path := OS.get_environment("GPU_SCENE_REPORT")
	var png_error := image.save_png(path + ".png")
	var file := FileAccess.open(path, FileAccess.WRITE)
	if png_error != OK or file == null:
		quit(4)
		return
	var report := {
		"gpu": device.get_device_name(),
		"driver": RenderingServer.get_current_rendering_driver_name(),
		"method": RenderingServer.get_current_rendering_method(),
		"colors": colors,
		"draws": root.get_render_info(Viewport.RENDER_INFO_TYPE_VISIBLE, Viewport.RENDER_INFO_DRAW_CALLS_IN_FRAME),
		"primitives": root.get_render_info(Viewport.RENDER_INFO_TYPE_VISIBLE, Viewport.RENDER_INFO_PRIMITIVES_IN_FRAME),
	}
	file.store_string(JSON.stringify(report, "  "))
	file.close()
	quit()
