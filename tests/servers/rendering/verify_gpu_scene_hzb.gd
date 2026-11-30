extends SceneTree
## Exercises real Forward+ draws in a warehouse with two banks of doors and crates.

var output := OS.get_environment("HZB_REPORT")
var fixture := OS.get_environment("HZB_FIXTURE")
var depth_witness := OS.get_environment("HZB_WITNESS") == "depth"
var vertex_stress := OS.get_environment("HZB_VERTEX_STRESS") == "1"
var report := {}
var doors: Array[MeshInstance3D] = []
var crates: Array[ArrayMesh] = []
var landmarks: ArrayMesh
var camera: Camera3D
var marker: MeshInstance3D
var east_view: SubViewport
var profiles := {}
const DOOR_PROBE := Vector3(-3.0, 0, -12.0)
const GAP_PROBE := Vector3(0, 0, -12.0)
const EAST := 34.0
const CARGO_COUNT := 1024

func _initialize() -> void:
	run.call_deferred()

func create_box(size: Vector3, priority: int) -> ArrayMesh:
	var shader := Shader.new()
	var body := "ALBEDO = tint.rgb;"
	if priority >= 0:
		body = "float light = 0.55 + 0.45 * max(dot(normalize(NORMAL), normalize(vec3(-0.4, 0.75, 0.7))), 0.0); ALBEDO = tint.rgb * light;"
	if priority == 10:
		body += "float aisle = step(abs(abs(UV.x - 0.5) - 0.34), 0.004); ALBEDO = mix(ALBEDO, vec3(0.70, 0.46, 0.12), aisle);"
	if depth_witness:
		# Encode the visible fragment's device-space depth in RGB for an independent image witness.
		body = "uint v = uint(round(clamp(FRAGCOORD.z, 0.0, 1.0) * 16777215.0)); ALBEDO = vec3(float((v >> 16u) & 255u), float((v >> 8u) & 255u), float(v & 255u)) / 255.0;"
	shader.code = "shader_type spatial; render_mode unshaded; instance uniform vec4 tint : source_color = vec4(1.0); void fragment() { " + body + " }"
	var material := ShaderMaterial.new()
	material.shader = shader
	material.render_priority = priority
	var src := BoxMesh.new()
	src.size = size
	if vertex_stress and priority >= 0 and priority < 3:
		src.subdivide_width = 15
		src.subdivide_height = 15
		src.subdivide_depth = 15
	var arrays := src.surface_get_arrays(0)
	if priority >= 0 and priority < 3:
		report.cargo_triangles = (arrays[Mesh.ARRAY_INDEX] as PackedInt32Array).size() / 3
	var surface := ArrayMesh.new()
	surface.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	surface.surface_set_material(0, material)
	return surface

func place(mesh: ArrayMesh, position: Vector3, tint: Color) -> MeshInstance3D:
	var node := MeshInstance3D.new()
	node.mesh = mesh
	node.position = position
	node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	node.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	root.add_child(node)
	node.set_instance_shader_parameter(&"tint", tint)
	return node

func add_camera(parent: Node, x: float) -> Camera3D:
	var result := Camera3D.new()
	result.set_perspective(58.0, 0.1, 70.0)
	result.position.x = x
	parent.add_child(result)
	result.make_current()
	return result

func make_warehouse() -> void:
	var env := WorldEnvironment.new()
	env.environment = Environment.new()
	env.environment.background_mode = Environment.BG_COLOR
	env.environment.background_color = Color.BLACK
	root.add_child(env)
	var door := create_box(Vector3(2.0, 5.0, 0.25), -100)
	landmarks = create_box(Vector3(0.45, 0.45, 0.45), -50)
	var deck := create_box(Vector3(13.4, 0.07, 0.65), 8)
	var upright := create_box(Vector3(0.08, 4.8, 0.65), 9)
	var floor_panel := create_box(Vector3(14.5, 0.08, 6.90), 10)
	var stripe := create_box(Vector3(1.65, 0.09, 0.04), 11)
	for i in 3:
		crates.append(create_box(Vector3(0.28 + i * 0.04, 0.23, 0.30), i))
	var colors := [Color("#86a5b0"), Color("#d7af72"), Color("#74917c")]
	for room in 2:
		var base := room * EAST
		# Separate boxes, no intersecting AABBs. Gaps between the two central panels stay visible.
		for col in [-3, -2, -1, 1, 2, 3]:
			var door_x: float = base + col * 2.1 - signi(col) * 0.40
			doors.append(place(door, Vector3(door_x, 0, -6), Color.BLUE))
			doors.append(place(stripe, Vector3(door_x, 1.3, -5.83), Color.GOLD))
		for bay in 4:
			place(floor_panel, Vector3(base, -2.65, -5.0 - 7.0 * bay), Color("#36414c"))
			var shelf_z := -16.0 - 3.0 * bay
			for side in [-1, 1]:
				place(upright, Vector3(base + side * 6.82, 0, shelf_z), Color("#ff7f29"))
			for level in 8:
				place(deck, Vector3(base, (level - 3.5) * 0.55 - 0.22, shelf_z), Color("#526478"))
		place(landmarks, Vector3(base, 0, -12), Color.MAGENTA if room == 0 else Color.CYAN)
		var panel_marker := place(landmarks, DOOR_PROBE + Vector3(base, 0, 0), Color.RED if room == 0 else Color.GREEN)
		if room == 0:
			marker = panel_marker
			marker.ignore_occlusion_culling = OS.get_environment("HZB_IGNORE_OCCLUSION") == "1"
		for layer in 4:
			for row in 8:
				for col in 16:
					var i := (layer + row + col) % 3
					var pos := Vector3(base + (col - 7.5) * 0.82, (row - 3.5) * 0.55, -16.0 - layer * 3.0)
					place(crates[i], pos, colors[i])
	camera = add_camera(root, 0)

func capture_view(view: Viewport, label: String, x: float) -> void:
	var image := view.get_texture().get_image()
	if image == null or image.is_empty() or image.save_png(output + "." + label + ".png") != OK:
		push_error("Failed to capture " + label)
		quit(4)
		return
	var probes := {}
	var cam := view.get_camera_3d()
	for key in ["gap", "door"]:
		var world_pos := (GAP_PROBE if key == "gap" else DOOR_PROBE) + Vector3(x, 0, 0)
		var pos := Vector2i(cam.unproject_position(world_pos))
		probes[key] = image.get_pixelv(pos).to_html(false)
	report.stages[label] = {"probes": probes, "size": [image.get_width(), image.get_height()]}

func capture(label: String, x := 0.0) -> void:
	# Capture the first completed draw after the preceding mutation, including camera cuts and deletion.
	await RenderingServer.frame_post_draw
	capture_view(root, label, x)

func set_open(is_open: bool) -> void:
	for door in doors:
		door.visible = !is_open

func correctness() -> void:
	for frame in 12:
		await process_frame
	await capture("closed")
	if vertex_stress or OS.get_environment("HZB_CLOSED_ONLY") == "1":
		for frame in 12:
			await process_frame
		return
	set_open(true)
	await capture("opened")
	marker.free()
	await capture("removed")
	marker = place(landmarks, DOOR_PROBE, Color.YELLOW)
	await capture("replaced")
	set_open(false)
	await capture("closed_again")
	camera.position.x = EAST
	await capture("camera_cut", EAST)
	east_view = SubViewport.new()
	east_view.msaa_3d = root.msaa_3d
	east_view.size = Vector2i(257, 153)
	east_view.world_3d = root.find_world_3d()
	east_view.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	root.add_child(east_view)
	add_camera(east_view, 0)
	await capture("two_east", EAST)
	capture_view(east_view, "two_west", 0)
	east_view.size = Vector2i(263, 157)
	set_open(true)
	await capture("two_east_open", EAST)
	capture_view(east_view, "two_west_resized", 0)
	# Give asynchronous indirect audit callbacks time to retire.
	for frame in 12:
		await process_frame

func timing() -> void:
	if fixture == "timed_open":
		set_open(true)
	var viewport := root.get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(viewport, true)
	for frame in 60:
		await process_frame
	var last := Time.get_ticks_usec()
	var samples := []
	for frame in 120:
		await process_frame
		var now := Time.get_ticks_usec()
		samples.append([RenderingServer.get_frame_setup_time_cpu() + RenderingServer.viewport_get_measured_render_time_cpu(viewport),
			RenderingServer.viewport_get_measured_render_time_gpu(viewport), (now - last) / 1000.0])
		last = now
	report.samples = samples

func read_profile() -> void:
	var rd := RenderingServer.get_rendering_device()
	var intervals := {}
	for i in range(0, rd.get_captured_timestamps_count() - 1):
		var label := rd.get_captured_timestamp_name(i)
		if label.begins_with("GPUScene HZB") or label == "Render Opaque Pass":
			intervals[label] = (rd.get_captured_timestamp_gpu_time(i + 1) - rd.get_captured_timestamp_gpu_time(i)) / 1000000.0
	if !intervals.is_empty():
		profiles[str(rd.get_captured_timestamps_frame())] = intervals

func profile_passes() -> void:
	for frame in 60:
		await process_frame
	for frame in 30:
		await process_frame
		RenderingServer.call_on_render_thread(read_profile)
	RenderingServer.force_sync()
	report.profiles_ms = profiles

func run() -> void:
	var rd := RenderingServer.get_rendering_device()
	if rd == null:
		quit(2)
		return
	report = {"driver": RenderingServer.get_current_rendering_driver_name(), "method": RenderingServer.get_current_rendering_method(),
		"gpu": rd.get_device_name(), "cargo": CARGO_COUNT, "stages": {}, "msaa_3d": root.msaa_3d,
		"depth_prepass": ProjectSettings.get_setting("rendering/driver/depth_prepass/enable")}
	make_warehouse()
	if fixture.begins_with("timed"):
		await timing()
	elif fixture == "profile":
		await profile_passes()
	else:
		await correctness()
	var file := FileAccess.open(output, FileAccess.WRITE)
	if !file:
		quit(4)
		return
	file.store_string(JSON.stringify(report))
	file.close()
	quit()
