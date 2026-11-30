extends SceneTree
## Main-window resident GPUScene fixture. Driven by verify_gpu_scene_resident.py.

const PROBES := {
	"near": Vector3(-0.8, -0.8, -3), "far": Vector3(-2, 2, -25),
	"moving_old": Vector3(1, 0, -9), "moving_new": Vector3(33, 0, -9),
	"hidden": Vector3(0, 2, -9), "removed": Vector3(-2, 0, -9),
	"replacement": Vector3(2, 2, -9), "boundary": Vector3(4.5, -1, -9),
}
var output_path := OS.get_environment("GPU_SCENE_RESIDENT_REPORT")
var report := {}
var mesh := ArrayMesh.new()

func _initialize() -> void:
	run.call_deferred()

func add_instance(position: Vector3, color := Color.WHITE) -> MeshInstance3D:
	var node := MeshInstance3D.new()
	node.mesh = mesh
	node.position = position
	node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	node.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	root.add_child(node)
	if color != Color.WHITE:
		node.set_instance_shader_parameter(&"marker", color)
	return node

func camera_at(x: float) -> Camera3D:
	var camera := Camera3D.new()
	camera.set_perspective(58, 0.1, 40)
	camera.position.x = x
	root.add_child(camera)
	return camera

func stage_begin(label: String) -> void:
	RenderingServer.force_sync()
	print("RESIDENT_STAGE_BEGIN ", label)

func stage_capture(label: String, camera: Camera3D) -> void:
	for frame in 12:
		await process_frame
	RenderingServer.force_draw(true)
	RenderingServer.force_sync()
	var image := root.get_texture().get_image()
	if image == null or image.is_empty() or image.save_png(output_path + "." + label + ".png") != OK:
		push_error("Failed to capture " + label)
		quit(4)
		return
	var probes := {}
	for key in PROBES:
		var pos := Vector2i(camera.unproject_position(PROBES[key]))
		if Rect2i(Vector2i.ZERO, image.get_size()).has_point(pos):
			probes[key] = image.get_pixelv(pos).to_html(false)
	report["stages"][label] = probes
	print("RESIDENT_STAGE_END ", label)

func finish() -> void:
	var file := FileAccess.open(output_path, FileAccess.WRITE)
	if file == null:
		quit(4)
		return
	file.store_string(JSON.stringify(report, "  "))
	file.close()
	quit()

func correctness(camera: Camera3D) -> void:
	report["stages"] = {}
	stage_begin("created")
	add_instance(PROBES.near, Color.RED)
	add_instance(PROBES.far, Color.BLUE)
	var moved := add_instance(PROBES.moving_old, Color.MAGENTA)
	var hidden := add_instance(PROBES.hidden, Color.GREEN)
	var removed := add_instance(PROBES.removed, Color.CYAN)
	add_instance(PROBES.boundary)
	for row in 8:
		for col in 12:
			# Positive-x members straddle the view boundary x=5 within a shared cell.
			add_instance(Vector3(4.1 + col * 0.32, -4.1 + row * 0.25, -9))
	await stage_capture("created", camera)
	stage_begin("steady")
	await stage_capture("steady", camera)
	stage_begin("moved")
	moved.position = PROBES.moving_new
	await stage_capture("moved", camera)
	stage_begin("hidden")
	hidden.visible = false
	await stage_capture("hidden", camera)
	stage_begin("deleted")
	removed.queue_free()
	await stage_capture("deleted", camera)
	stage_begin("replaced")
	add_instance(PROBES.replacement, Color.YELLOW)
	await stage_capture("replaced", camera)
	stage_begin("camera2")
	var second := camera_at(PROBES.moving_new.x)
	second.make_current()
	await stage_capture("camera2", second)
	stage_begin("restored")
	camera.make_current()
	hidden.visible = true
	moved.position = PROBES.moving_old
	await stage_capture("restored", camera)
	finish()

func fallback(camera: Camera3D) -> void:
	var shader := Shader.new()
	shader.code = "shader_type spatial; render_mode unshaded; varying flat int original_id; void vertex() { original_id = INSTANCE_ID; } void fragment() { ALBEDO = original_id == 0 ? vec3(0,0,1) : vec3(1,1,0); }"
	var material := ShaderMaterial.new()
	material.shader = shader
	for x: float in [-1.0, 1.0]:
		add_instance(Vector3(x, 0, -9)).material_override = material
	for index in 12:
		add_instance(Vector3(4.1 + index * 0.32, -1, -9))
	for frame in 15:
		await process_frame
	stage_begin("fallback")
	for frame in 8:
		await process_frame
	RenderingServer.force_draw(true)
	RenderingServer.force_sync()
	var image := root.get_texture().get_image()
	if image == null or image.save_png(output_path + ".fallback.png") != OK:
		quit(4)
		return
	var colors := []
	for x: float in [-1.0, 1.0, 4.1]:
		var pixel := Vector2i(camera.unproject_position(Vector3(x, -1 if x > 4 else 0, -9)))
		colors.append(image.get_pixelv(pixel).to_html(false))
	report["probes"] = colors
	print("RESIDENT_STAGE_END fallback")
	finish()

func make_subview(x: float) -> SubViewport:
	var viewport := SubViewport.new()
	viewport.size = Vector2i(192, 192)
	viewport.world_3d = root.find_world_3d()
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	root.add_child(viewport)
	var camera := Camera3D.new()
	camera.set_perspective(58, 0.1, 40)
	camera.position.x = x
	viewport.add_child(camera)
	camera.make_current()
	return viewport

func capture_subviews(label: String, left: SubViewport, right: SubViewport) -> void:
	var probes := {}
	for frame in 12:
		await process_frame
	RenderingServer.force_draw(true)
	RenderingServer.force_sync()
	for view: SubViewport in [left, right]:
		var image := view.get_texture().get_image()
		var prefix := "left" if view == left else "right"
		if image == null or image.save_png(output_path + "." + label + "-" + prefix + ".png") != OK:
			quit(4)
			return
		var camera := view.get_camera_3d()
		for x: float in [-1.0, 1.0, 4.1]:
			var pos := Vector3(camera.position.x + x, -1 if x > 4 else 0, -9)
			probes["%s_%s" % [prefix, x]] = image.get_pixelv(Vector2i(camera.unproject_position(pos))).to_html(false)
	report[label] = probes

func two_views() -> void:
	root.disable_3d = true
	var left := make_subview(0)
	var right := make_subview(32)
	var moving := add_instance(Vector3(1, 0, -9), Color.RED)
	add_instance(Vector3(33, 0, -9), Color.GREEN)
	for center: float in [0.0, 32.0]:
		for col in 12:
			add_instance(Vector3(center + 4.1 + col * 0.32, -1, -9))
	stage_begin("two_views")
	await capture_subviews("initial", left, right)
	moving.position.x = 31
	await capture_subviews("transferred", left, right)
	print("RESIDENT_STAGE_END two_views")
	finish()

func performance(measure: bool) -> void:
	# 10k separate one-surface instances. The perspective boundary intersects both 16-unit cells on either side of X=0.
	for row in 100:
		for col in 100:
			var x := lerpf(-11.5, 11.5, col / 99.0)
			var y := lerpf(-4.5, 4.5, row / 99.0)
			add_instance(Vector3(x, y, -7.0 - 0.02 * row))
	report["nodes"] = 10000
	var viewport := root.get_viewport_rid()
	if not measure:
		for frame in 30:
			await process_frame
		report["viewport_draws"] = root.get_render_info(Viewport.RENDER_INFO_TYPE_VISIBLE, Viewport.RENDER_INFO_DRAW_CALLS_IN_FRAME)
		report["viewport_primitives"] = root.get_render_info(Viewport.RENDER_INFO_TYPE_VISIBLE, Viewport.RENDER_INFO_PRIMITIVES_IN_FRAME)
		finish()
		return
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
	report["columns_ms"] = ["cpu_render", "gpu_viewport", "frame_interval"]
	report["samples"] = samples
	finish()

func run() -> void:
	var device := RenderingServer.get_rendering_device()
	if device == null:
		quit(2)
		return
	var mode := OS.get_environment("GPU_SCENE_RESIDENT_FIXTURE")
	var benchmark := mode == "timed" or mode == "audit"
	var shader := Shader.new()
	if benchmark:
		shader.code = "shader_type spatial; render_mode unshaded; void fragment() { ALBEDO = vec3(1); }"
	else:
		shader.code = "shader_type spatial; render_mode unshaded; instance uniform vec4 marker : source_color = vec4(1.0); void fragment() { ALBEDO = marker.rgb; }"
	var material := ShaderMaterial.new()
	material.shader = shader
	var box := BoxMesh.new()
	box.size = Vector3(0.12, 0.07, 0.05) if benchmark else Vector3(0.28, 0.2, 0.15)
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, box.surface_get_arrays(0))
	mesh.surface_set_material(0, material)
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.background_color = Color.BLACK
	root.add_child(world)
	var camera := camera_at(0)
	camera.make_current()
	report = {"gpu": device.get_device_name(), "driver": RenderingServer.get_current_rendering_driver_name(),
		"method": RenderingServer.get_current_rendering_method(), "fixture": mode}
	if mode == "views":
		await two_views()
	elif mode == "fallback":
		await fallback(camera)
	elif benchmark:
		await performance(mode == "timed")
	else:
		await correctness(camera)
