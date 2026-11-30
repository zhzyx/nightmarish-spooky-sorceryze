extends SceneTree
## GPU velocity and camera-cut regression for a real desktop viewport.
## DEFERRED_TEMPORAL_REPORT names the output file; DEFERRED_TEMPORAL_MODE is "taa" or "vendor".

const SIZE := Vector2i(192, 128)
const ORTHO_HEIGHT := 4.0

class MotionProbe extends CompositorEffect:
	var armed := false
	var buffers: RenderSceneBuffersRD
	var pre_color := PackedFloat32Array()
	var completed := PackedFloat32Array()
	var history_id := 0
	var coverage := -1
	var shader := RID()
	var pipeline := RID()
	var sampler := RID()
	var result := RID()
	var failure := ""

	var terrain_scales: Array[float] = []

	func read_terrain_scales(commands: RID, instances: RID) -> void:
		terrain_scales.clear()
		var rd := RenderingServer.get_rendering_device()
		var args := rd.buffer_get_data(commands, 0, 20)
		var count := args.decode_u32(4)
		if count == 0:
			return
		# Native compacted rows contain three transform vectors and INSTANCE_CUSTOM.
		var transforms := rd.buffer_get_data(instances, 0, count * 64)
		for i in count:
			var scale := transforms.decode_float(i * 64)
			if not terrain_scales.has(scale):
				terrain_scales.append(scale)
		terrain_scales.sort()

	func _init() -> void:
		effect_callback_type = EFFECT_CALLBACK_TYPE_POST_OPAQUE

	func _render_callback(_stage: int, data: RenderData) -> void:
		if not armed:
			return
		armed = false
		buffers = data.get_render_scene_buffers() as RenderSceneBuffersRD
		pre_color = read_square(buffers.get_color_layer(0))
		coverage = -1
		if buffers.has_texture(&"deferred_opaque", &"instance"):
			var size := buffers.get_internal_size()
			var raw := RenderingServer.get_rendering_device().texture_get_data(buffers.get_texture(&"deferred_opaque", &"instance"), 0)
			if raw.size() == size.x * size.y * 8:
				coverage = raw.decode_u32((size.x * (size.y >> 1) + (size.x >> 1)) * 8 + 4) & 255

	func read_final() -> void:
		var color := buffers.get_color_layer(0)
		history_id = 0
		if buffers.has_texture(&"taa", &"history"):
			color = buffers.get_texture(&"taa", &"history")
			history_id = color.get_id()
		elif buffers.has_texture(&"render_buffers", &"color_upscaled"):
			color = buffers.get_texture_slice(&"render_buffers", &"color_upscaled", 0, 0, 1, 1)
		completed = read_square(color)

	func read_square(color: RID) -> PackedFloat32Array:
		var rd := RenderingServer.get_rendering_device()
		if not shader.is_valid():
			var src := RDShaderSource.new()
			src.source_compute = """#version 450
layout(local_size_x = 8, local_size_y = 8) in;
layout(set=0, binding=0) uniform sampler2D velocity;
layout(set=0, binding=1) uniform sampler2D color;
layout(set=0, binding=2) uniform sampler2D depth;
layout(set=0, binding=3, std430) writeonly buffer Samples { vec4 samples[]; };
void main() {
    ivec2 size = textureSize(velocity, 0);
    ivec2 p = size / 2 + ivec2(gl_LocalInvocationID.xy) - 4;
    ivec2 cp = ivec2((vec2(p) + 0.5) * vec2(textureSize(color, 0)) / vec2(size));
    samples[gl_LocalInvocationIndex] = vec4(texelFetch(velocity, p, 0).xy * vec2(size), texelFetch(color, cp, 0).r, texelFetch(depth, p, 0).r);
}
"""
			var spirv := rd.shader_compile_spirv_from_source(src)
			if not spirv.compile_error_compute.is_empty():
				failure = spirv.compile_error_compute
				return PackedFloat32Array()
			shader = rd.shader_create_from_spirv(spirv)
			pipeline = rd.compute_pipeline_create(shader)
			sampler = rd.sampler_create(RDSamplerState.new())
			result = rd.storage_buffer_create(64 * 16)
		var uniforms: Array[RDUniform] = []
		for tex in [buffers.get_velocity_layer(0), color, buffers.get_depth_layer(0)]:
			var image := RDUniform.new()
			image.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
			image.binding = uniforms.size()
			image.add_id(sampler)
			image.add_id(tex)
			uniforms.append(image)
		var output := RDUniform.new()
		output.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
		output.binding = 3
		output.add_id(result)
		uniforms.append(output)
		var bindings := rd.uniform_set_create(uniforms, shader, 0)
		if not bindings.is_valid():
			failure = "Motion readback bindings unavailable"
			return PackedFloat32Array()
		var list := rd.compute_list_begin()
		rd.compute_list_bind_compute_pipeline(list, pipeline)
		rd.compute_list_bind_uniform_set(list, bindings, 0)
		rd.compute_list_dispatch(list, 1, 1, 1)
		rd.compute_list_end()
		var samples := rd.buffer_get_data(result).to_float32_array()
		rd.free_rid(bindings)
		return samples

	func release() -> void:
		var rd := RenderingServer.get_rendering_device()
		for resource in [result, sampler, pipeline, shader]:
			if resource.is_valid():
				rd.free_rid(resource)

var viewport := SubViewport.new()
var probe := MotionProbe.new()
var rows: Array[Dictionary] = []
var ok := true
var mode: String
var requested: int

func _initialize() -> void:
	run.call_deferred()

func read_frame() -> void:
	probe.armed = true
	await RenderingServer.frame_post_draw
	RenderingServer.call_on_render_thread(probe.read_final)
	RenderingServer.force_sync()

func measure(phase: String, expected: Vector2, radial_scale: float = 0.0) -> void:
	if probe.completed.size() != 256:
		ok = false
		return
	var errors: Array[float] = []
	for i in 64:
		var actual := Vector2(probe.completed[4 * i], probe.completed[4 * i + 1])
		var center_offset := Vector2(float(i % 8) - 3.5, float(i >> 3) - 3.5)
		errors.append(actual.distance_to(expected + center_offset * radial_scale))
	errors.sort()
	var p95 := errors[60]
	rows.append({"case": phase, "expected_center_px": [expected.x, expected.y], "radial_scale": radial_scale, "actual_top_left_px": [probe.completed[0], probe.completed[1]], "error_p95_px": p95, "center_model": probe.coverage})
	ok = ok and is_finite(p95) and p95 <= 0.5

func warm_terrain(camera: Camera3D, dx: float, pixels_per_unit: float) -> bool:
	# Cold D3D12 PSOs finish asynchronously. Simulation frame counts alone do
	# not show when geometry, motion and the final route are all available.
	var start := Time.get_ticks_msec()
	var stable := start
	var origin := camera.position.x
	var history := probe.history_id
	var outbound := true
	while Time.get_ticks_msec() - start < 15000:
		await process_frame
		camera.position.x = origin + dx if outbound else origin
		await read_frame()
		var expected := Vector2(dx * pixels_per_unit * (1.0 if outbound else -1.0), 0)
		var ready := probe.completed.size() == 256 and probe.pre_color[3] > 0.00001
		if ready:
			var velocity := Vector2(probe.completed[0], probe.completed[1])
			ready = velocity.distance_to(expected) <= 0.5 and (requested == 0 or probe.coverage == 1)
		if not ready or probe.history_id != history:
			stable = Time.get_ticks_msec()
		history = probe.history_id
		if not outbound and Time.get_ticks_msec() - stable >= 750:
			return true
		outbound = not outbound
	return false

func make_camera() -> Camera3D:
	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = ORTHO_HEIGHT
	camera.position.z = 3.0
	viewport.add_child(camera)
	camera.current = true
	return camera

func run() -> void:
	mode = OS.get_environment("DEFERRED_TEMPORAL_MODE")
	requested = int(ProjectSettings.get_setting("rendering/renderer/forward_plus/opaque_shading", 0))
	viewport.size = SIZE
	viewport.own_world_3d = true
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	if mode == "vendor":
		# Native SDKs have minimum dimensions per preset.
		viewport.size = Vector2i(1440, 810)
		viewport.scaling_3d_mode = Viewport.SCALING_3D_MODE_AUTO
		viewport.scaling_3d_scale = 2.0 / 3.0
	else:
		mode = "taa"
		viewport.use_taa = true
	root.add_child(viewport)
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	world.environment.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	world.compositor = Compositor.new()
	world.compositor.compositor_effects = [probe]
	viewport.add_child(world)
	var camera := make_camera()
	var mesh := MeshInstance3D.new()
	var quad := QuadMesh.new()
	quad.size = Vector2(2.0, 2.0)
	mesh.mesh = quad
	var mat := StandardMaterial3D.new()
	mat.emission_enabled = true
	mat.emission = Color(0.1, 0.2, 0.3)
	mesh.material_override = mat
	viewport.add_child(mesh)
	var floor_mesh := MeshInstance3D.new()
	var base := QuadMesh.new()
	base.size = Vector2(6, 4)
	floor_mesh.position.z = -0.3
	floor_mesh.mesh = base
	floor_mesh.material_override = mat
	viewport.add_child(floor_mesh)
	for i in 90:
		await process_frame
	await read_frame()
	var input := probe.buffers.get_internal_size()
	var px_per_unit := input.y / ORTHO_HEIGHT
	measure("static_jitter", Vector2.ZERO)
	ok = ok and (requested == 0 or probe.coverage == 1)
	await process_frame
	mesh.position.x += 3.0 / px_per_unit
	await read_frame()
	measure("rigid_x", Vector2(-3, 0))
	await process_frame
	camera.position.y += 2.0 / px_per_unit
	await read_frame()
	measure("camera_y", Vector2(0, -2))
	var wind := ShaderMaterial.new()
	wind.shader = Shader.new()
	# The material encodes the exact displacement in red, so the independent
	# expected velocity does not rely on frame scheduling or a wall-clock estimate.
	wind.shader.code = """shader_type spatial;
render_mode unshaded;
void vertex() { VERTEX.x += 0.25 * sin(TIME * 8.0); }
void fragment() { ALBEDO = vec3(0.5 + 0.25 * sin(TIME * 8.0), 0.15, 0.1); }
"""
	mesh.material_override = wind
	for i in 40:
		await process_frame
	await read_frame()
	for step in 12:
		var last_r := probe.pre_color[2]
		await process_frame
		await read_frame()
		measure("wind_%02d" % step, Vector2((last_r - probe.pre_color[2]) * px_per_unit, 0))
	var old_history := probe.history_id
	await process_frame
	print("Temporal fixture camera cut")
	var second_camera := make_camera()
	second_camera.position = camera.position
	mesh.material_override = mat
	mat.emission = Color(0.8, 0.1, 0.1)
	await read_frame()
	var cut_delta := absf(probe.pre_color[2] - probe.completed[2])
	if mode == "taa":
		ok = ok and old_history != 0 and probe.history_id != old_history and cut_delta <= 0.002
	else:
		# Check the dispatched SDK output on the cut frame in a constant-color ROI.
		ok = ok and cut_delta <= 0.02
	var cut_history_changed: Variant = probe.history_id != old_history if mode == "taa" else null
	# Traverse the generated height field and the directly registered indexed surface.
	# With a top-down orthographic camera, the analytical velocity is independent
	# of sampled height. Require real depth in the ROI to exclude background.
	mesh.visible = false
	floor_mesh.visible = false
	var script := get_script() as Script
	var fixtures := script.resource_path.get_base_dir().path_join("../../../samples/deferred-benchmark").simplify_path()
	for fixture_name in ["raw_terrain", "terrain"]:
		second_camera.position = Vector3(2.0, 12.0, 2.0)
		second_camera.rotation = Vector3(-PI * 0.5, 0.0, 0.0)
		var empty_red := 0.0
		if fixture_name == "raw_terrain":
			# Establish the previous camera and the uncovered HDR color before registration.
			world.environment.ambient_light_color = Color(0.45, 0.45, 0.45)
			await process_frame
			await read_frame()
			empty_red = probe.pre_color[2]
			await process_frame
		var fixture_script := load(fixtures.path_join(fixture_name + "_fixture.gd")) as GDScript
		if fixture_script == null:
			push_error("Missing terrain regression fixture")
			quit(2)
			return
		var fixture := fixture_script.new() as Node3D
		viewport.add_child(fixture)
		if fixture.call("setup", viewport, second_camera, 1) != OK:
			quit(2)
			return
		var dx := 0.25 if fixture_name == "raw_terrain" else 2.0
		if fixture_name == "raw_terrain":
			# Sample the first registered draw, before warmup. Depth alone can pass
			# even when the terrain's color/velocity PSO was unavailable.
			print("Temporal fixture first raw terrain draw")
			second_camera.position.x += dx
			await read_frame()
			measure("raw_terrain_first_draw", Vector2(dx * px_per_unit, 0))
			var color_delta := absf(probe.pre_color[2] - empty_red)
			rows.back()["covered_depth"] = probe.pre_color[3]
			rows.back()["hdr_red_difference_from_uncovered"] = color_delta
			ok = ok and probe.pre_color[3] > 0.00001 and color_delta > 0.002
			await process_frame
			second_camera.position.x -= dx
			await read_frame()
		var ready := await warm_terrain(second_camera, dx, px_per_unit)
		rows.append({"case": fixture_name + "_warmup", "ready": ready})
		ok = ok and ready
		var traversal_history := probe.history_id
		for step in 6:
			await process_frame
			second_camera.position.x += dx
			await read_frame()
			var has_surface := probe.pre_color[3] > 0.00001
			measure("%s_cross_%d" % [fixture_name, step], Vector2(dx * px_per_unit, 0))
			rows.back()["covered_depth"] = probe.pre_color[3]
			ok = ok and has_surface and (requested == 0 or probe.coverage == 1)
		if mode == "taa":
			rows.back()["native_history_stable"] = probe.history_id == traversal_history
			ok = ok and probe.history_id == traversal_history
		if fixture_name == "terrain":
			var terrain := fixture.get("terrain") as Terrain3D
			var multimesh := terrain.get_quadtree_multimesh_rid()
			var commands := RenderingServer.multimesh_get_command_buffer_rd_rid(multimesh)
			var instances := RenderingServer.multimesh_get_buffer_rd_rid(multimesh)
			# The production culler deliberately ignores camera altitude for orthographic
			# views. A perspective climb crosses actual quadtree LOD thresholds.
			second_camera.projection = Camera3D.PROJECTION_PERSPECTIVE
			second_camera.fov = 60
			for j in 12:
				await process_frame
			await read_frame()
			traversal_history = probe.history_id
			var observed: Array[float] = []
			var near_scales: Array[float] = []
			for i in 81:
				await process_frame
				# Eight units per frame stays below the runtime camera-cut threshold.
				second_camera.position.y = 12.0 + 8.0 * i
				if i % 8 != 0:
					continue
				await read_frame()
				RenderingServer.call_on_render_thread(probe.read_terrain_scales.bind(commands, instances))
				RenderingServer.force_sync()
				for scale in probe.terrain_scales:
					if not observed.has(scale):
						observed.append(scale)
				if i == 0:
					near_scales = probe.terrain_scales.duplicate()
				# The known nearly flat ROI is at -0.2 m. A translation orthogonal
				# to its plane produces this radial scale around the principal point.
				var radial := 8.0 / (second_camera.position.y - 8.0 + 0.2) if i != 0 else 0.0
				measure("height_lod_%02d" % i, Vector2.ZERO, radial)
				rows.back()["visible_tile_scales"] = probe.terrain_scales.duplicate()
				rows.back()["covered_depth"] = probe.pre_color[3]
				ok = ok and probe.pre_color[3] > 0.00001
			ok = ok and observed.size() >= 2 and near_scales != probe.terrain_scales
			if mode == "taa":
				rows.back()["native_history_stable"] = traversal_history == probe.history_id
				ok = ok and traversal_history == probe.history_id
			await process_frame
			print("Temporal fixture height edit")
			terrain.data.set_height(Vector3(14, 0, 2), 3.0)
			terrain.data.update_maps(Terrain3DRegion.TYPE_HEIGHT)
			await read_frame()
			if mode == "taa":
				rows.append({"case": "height_edit", "native_history_replaced": traversal_history != probe.history_id})
				ok = ok and traversal_history != probe.history_id
			else:
				# A successful backend reset is recorded by the SDK dispatch after the edit marker.
				rows.append({"case": "height_edit", "dispatch_log_marker": "Temporal fixture height edit"})
		fixture.call("release")
		fixture.free()
	var provider := viewport.get_upscaling_info()
	if mode == "vendor":
		ok = ok and str(provider).contains("DLSS")
	var report := {"ok": ok and probe.failure.is_empty(), "mode": mode, "requested": requested,
		"driver": RenderingServer.get_current_rendering_driver_name(), "internal": [input.x, input.y],
		"effective": provider, "samples_per_roi": 64, "threshold_px": 0.5,
		"cut_history_changed": cut_history_changed, "cut_hdr_difference": cut_delta,
		"failure": probe.failure, "measurements": rows}
	var path := OS.get_environment("DEFERRED_TEMPORAL_REPORT")
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		push_error("Set DEFERRED_TEMPORAL_REPORT to a writable JSON path")
		quit(2)
		return
	file.store_string(JSON.stringify(report, "  "))
	file.close()
	RenderingServer.call_on_render_thread(probe.release)
	RenderingServer.force_sync()
	quit(0 if report.ok else 1)
