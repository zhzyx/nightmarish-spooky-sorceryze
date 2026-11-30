extends Node

const SUBMIT_PREFIX := "deferred_benchmark_submit_"
const SCENE_CULL_MASK := 1
const LIGHT_RESPONSE_MIN := 0.0002
const PROFILE_NAMES := [
	"Render Depth Pre-Pass", "Prepare Depth for SSAO/SSIL", "Process SSAO", "Pre Opaque Render",
	"Deferred GBuffer", "Deferred Lighting", "Deferred Opaque End",
	"Deferred Forward Material", "Deferred Terrain Indirect", "Forward Terrain Indirect", "Shadow Terrain Indirect", "Depth Terrain Indirect", "Process SSCS",
	"Forward Opaque", "Forward Opaque End", "Render Opaque Pass", "Render Motion Pass", "Temporal Upscaling",
	"Process Post Opaque Compositor Effects", "Render 3D Transparent Pass", "< Render 3D Scene",
	"Process SSR", "SSR Result Ready",
]

class HDRProbe extends CompositorEffect:
	const COPY_HDR := """
#version 450
layout(local_size_x = 8, local_size_y = 8) in;
layout(set = 0, binding = 0) uniform sampler2D source_color;
layout(set = 0, binding = 1, std430) writeonly buffer HDRPixels { vec4 pixels[]; };
void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	ivec2 size = textureSize(source_color, 0);
	if (any(greaterThanEqual(pixel, size))) {
		return;
	}
	pixels[pixel.y * size.x + pixel.x] = texelFetch(source_color, pixel, 0);
}
"""
	var armed := false
	var image: Image
	var failure := ""
	var shader: RID
	var pipeline: RID
	var sampler: RID
	var pixels: RID
	var uniforms: RID
	var source_color: RID
	var capture_size: Vector2i
	var read_velocity := false

	func _render_callback(_callback_type: int, render_data: RenderData) -> void:
		if not armed:
			return
		armed = false
		var buffers := render_data.get_render_scene_buffers() as RenderSceneBuffersRD
		if buffers == null:
			failure = "Missing RenderSceneBuffersRD"
			return
		var device := RenderingServer.get_rendering_device()
		var color := buffers.get_velocity_texture() if read_velocity else buffers.get_color_texture()
		var size := buffers.get_internal_size()
		if not pipeline.is_valid() and not prepare(device, color, size):
			return
		if color != source_color or size != capture_size:
			failure = "Internal HDR texture changed during capture"
			return
		var commands := device.compute_list_begin()
		device.compute_list_bind_compute_pipeline(commands, pipeline)
		device.compute_list_bind_uniform_set(commands, uniforms, 0)
		device.compute_list_dispatch(commands, ceili(size.x / 8.0), ceili(size.y / 8.0), 1)
		device.compute_list_end()
		var error := device.buffer_get_data_async(pixels, _received)
		if error != OK:
			failure = "HDR buffer_get_data_async returned %s" % error_string(error)

	func prepare(device: RenderingDevice, color: RID, size: Vector2i) -> bool:
		var format := device.texture_get_format(color)
		var supported := [RenderingDevice.DATA_FORMAT_R16G16_SFLOAT] if read_velocity else [RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT, RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT]
		if format.format not in supported:
			failure = "Unexpected internal linear HDR source format %d" % format.format
			return false
		var source := RDShaderSource.new()
		source.source_compute = COPY_HDR.strip_edges()
		var spirv := device.shader_compile_spirv_from_source(source)
		if not spirv.compile_error_compute.is_empty():
			failure = spirv.compile_error_compute
			return false
		shader = device.shader_create_from_spirv(spirv)
		pipeline = device.compute_pipeline_create(shader)
		sampler = device.sampler_create(RDSamplerState.new())
		pixels = device.storage_buffer_create(size.x * size.y * 16)
		if not pipeline.is_valid() or not sampler.is_valid() or not pixels.is_valid():
			failure = "Could not create the diagnostic HDR copy pipeline or buffers"
			return false
		var input_binding := RDUniform.new()
		input_binding.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
		input_binding.binding = 0
		input_binding.add_id(sampler)
		input_binding.add_id(color)
		var output_binding := RDUniform.new()
		output_binding.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
		output_binding.binding = 1
		output_binding.add_id(pixels)
		uniforms = device.uniform_set_create([input_binding, output_binding], shader, 0)
		if not uniforms.is_valid():
			failure = "Could not bind diagnostic HDR copy resources"
			return false
		source_color = color
		capture_size = size
		return true

	func _received(data: PackedByteArray) -> void:
		if data.size() != capture_size.x * capture_size.y * 16:
			failure = "Unexpected HDR readback size %d" % data.size()
			return
		image = Image.create_from_data(capture_size.x, capture_size.y, false, Image.FORMAT_RGBAF, data)

	func release_rd() -> void:
		var device := RenderingServer.get_rendering_device()
		for resource in [uniforms, pixels, sampler, pipeline, shader]:
			if resource.is_valid():
				device.free_rid(resource)


var options: Dictionary
var combined_probe: ReflectionProbe
var track_probe_capture := false
var last_probe_profile_frame := -1
var forward_probe_captures := 0
var probe_filter_steps := 0
var viewport: SubViewport
var rd: RenderingDevice
var probe: HDRProbe
var lights: Array[OmniLight3D] = []
var light_manifest: Array[Dictionary] = []
var probe_light: Light3D
var environment_fixture: RefCounted
var terrain_fixture: Node3D
var terrain_setup_error: Error = OK
var submissions := 0
var last_observed_serial := -1
var last_observed_submit_cpu := -1
var begin_marker: String
var end_marker: String
var output: String

func _ready() -> void:
	run.call_deferred()

func run() -> void:
	output = OS.get_environment("DEFERRED_BENCHMARK_OUTPUT")
	if output.is_empty():
		output = ProjectSettings.globalize_path("user://deferred-benchmark")
	var error := DirAccess.make_dir_recursive_absolute(output)
	if error != OK:
		fail("Cannot create output directory: %s" % error_string(error))
		return
	var config := OS.get_environment("DEFERRED_BENCHMARK_CONFIG")
	options = JSON.parse_string(config) as Dictionary if not config.is_empty() else {
		"width": 320, "height": 180, "lights": 64, "warmup": 16,
		"frames": 12, "mode": "capture", "scene": "opaque", "verify_lights": false,
	}
	if options.is_empty():
		fail("Benchmark configuration is empty")
		return
	RenderingServer.set_render_loop_enabled(false)
	rd = RenderingServer.get_rendering_device()
	if rd == null or RenderingServer.get_current_rendering_method() != "forward_plus" or RenderingServer.get_current_rendering_driver_name() != options.get("driver", "vulkan"):
		fail("The requested Forward+ rendering device is required")
		return
	build_scene()
	if terrain_setup_error != OK:
		fail("GPU terrain fixture setup: " + error_string(terrain_setup_error))
		return
	await get_tree().process_frame
	var manifest := {
		"config": options,
		"engine": Engine.get_version_info(),
		"renderer": RenderingServer.get_current_rendering_method(),
		"driver": RenderingServer.get_current_rendering_driver_name(),
		"adapter": rd.get_device_name(),
		"vendor": RenderingServer.get_video_adapter_vendor(),
		"api": RenderingServer.get_video_adapter_api_version(),
		"requested": int(ProjectSettings.get_setting("rendering/renderer/forward_plus/opaque_shading", -1)),
		"viewport_rid": str(viewport.get_viewport_rid().get_id()),
		"lights": light_manifest,
		"roi": [int(viewport.size.x / 2.0) - 3, int(viewport.size.y / 2.0) - 3, 7, 7],
	}
	if environment_fixture != null:
		manifest["environment_regions"] = environment_fixture.regions(self)
	if probe_light != null:
		manifest["probe_light"] = {"class": probe_light.get_class(), "shadows": probe_light.shadow_enabled, "energy": probe_light.light_energy}
	if options.mode == "timing":
		manifest.merge(await record_timings())
	else:
		manifest.merge(await record_images(manifest.roi))
		probe.release_rd()
	write_json("run.json", manifest)
	if terrain_fixture != null:
		terrain_fixture.call("release")
	if manifest.has("failure"):
		fail(manifest.failure)
		return
	get_tree().quit()

func build_scene() -> void:
	viewport = SubViewport.new()
	viewport.name = "BenchmarkView"
	viewport.size = Vector2i(int(options.width), int(options.height))
	viewport.own_world_3d = true
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	viewport.msaa_3d = Viewport.MSAA_DISABLED
	viewport.use_taa = false
	viewport.scaling_3d_scale = 1.0
	add_child(viewport)
	var viewport_rid := viewport.get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(viewport_rid, true)
	begin_marker = "vp_begin_%d" % viewport_rid.get_id()
	end_marker = "vp_end_%d" % viewport_rid.get_id()

	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = Color(0.04, 0.045, 0.06)
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	environment.ambient_light_color = Color(0.6, 0.65, 0.7)
	environment.ambient_light_energy = 0.24
	environment.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	environment.ssao_enabled = options.get("ssao", false)
	var world := WorldEnvironment.new()
	world.environment = environment
	if options.get("combined_reflections", false):
		environment.ssr_enabled = true
		combined_probe = ReflectionProbe.new()
		combined_probe.position = Vector3(2.0, 2.0, 2.0)
		combined_probe.size = Vector3(12.0, 9.0, 12.0)
		combined_probe.update_mode = ReflectionProbe.UPDATE_ONCE
		combined_probe.box_projection = true
		combined_probe.blend_distance = 1.0
		combined_probe.ambient_mode = ReflectionProbe.AMBIENT_COLOR
		combined_probe.ambient_color = Color(0.24, 0.34, 0.49)
		combined_probe.ambient_color_energy = 0.8
		viewport.add_child(combined_probe)
		track_probe_capture = options.mode == "capture"
	if options.mode == "capture":
		probe = HDRProbe.new()
		probe.effect_callback_type = CompositorEffect.EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
		var compositor := Compositor.new()
		compositor.compositor_effects = [probe]
		world.compositor = compositor
	viewport.add_child(world)

	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = 4.0
	camera.position = Vector3(0, 0, 6)
	camera.near = 0.1
	camera.far = 30.0
	viewport.add_child(camera)
	camera.make_current()

	if options.scene in ["terrain", "combined"]:
		camera.position = Vector3(3.4, 3.2, 6.2)
		camera.look_at(Vector3(2.0, 0.05, 2.0))

	var plate := QuadMesh.new()
	plate.size = Vector2(5.2, 3.35)
	if options.scene not in ["terrain", "combined"]:
		add_mesh(plate, Vector3.ZERO, make_material(Color(0.68, 0.63, 0.56), 0.52, 0.0))
	if options.get("ssao_contact_fixture", false):
		# A raised corner gives every quality tier a measurable contact shadow on the plate.
		var contact_material := make_material(Color(0.82, 0.78, 0.73), 0.65, 0.0)
		var sill := BoxMesh.new()
		sill.size = Vector3(1.55, 0.2, 0.42)
		add_mesh(sill, Vector3(-0.48, -0.93, 0.20), contact_material)
		var jamb := BoxMesh.new()
		jamb.size = Vector3(0.2, 1.15, 0.42)
		add_mesh(jamb, Vector3(-1.16, -0.45, 0.20), contact_material)
		environment.ssao_radius = 0.75
		environment.ssao_intensity = 2.0
		environment.ssao_light_affect = 1.0
		environment.ssao_ao_channel_affect = 1.0
	var sphere := SphereMesh.new()
	sphere.radius = 0.62
	sphere.height = 1.24
	sphere.radial_segments = 64
	sphere.rings = 32
	var caster := add_mesh(sphere, Vector3(-1.35, 0.25, 0.55), make_material(Color(0.69, 0.46, 0.27), 0.31, 0.65))
	if options.scene in ["sun", "sun-shadow", "omni-shadow", "spot-shadow", "terrain", "combined"]:
		caster.position.z = 0.72
		caster.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
		if options.scene in ["terrain", "combined"]:
			caster.position = Vector3(1.6, 0.72, 1.9)
		build_feature_scene()
	if options.scene == "transparent" or options.get("with_glass", false):
		var glass := BoxMesh.new()
		glass.size = Vector3(0.91, 1.43, 0.12)
		var material := make_material(Color(0.16, 0.58, 0.84, 0.44), 0.42, 0.0)
		material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		add_mesh(glass, Vector3(1.29, 0.12, 0.74), material)
		var rear := make_material(Color(0.78, 0.21, 0.13, 0.61), 0.52, 0.0)
		rear.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		add_mesh(glass, Vector3(1.13, 0.23, 0.42), rear)
	elif options.scene == "fallback":
		var shader := Shader.new()
		shader.code = """
shader_type spatial;
render_mode diffuse_burley, specular_schlick_ggx;
void fragment() { ALBEDO = vec3(0.63, 0.22, 0.42); ROUGHNESS = 0.42; DEPTH = FRAGCOORD.z; }
void light() { DIFFUSE_LIGHT += max(dot(NORMAL, LIGHT), 0.0) * LIGHT_COLOR * ATTENUATION / PI; }
"""
		var material := ShaderMaterial.new()
		material.shader = shader
		add_mesh(sphere, Vector3(1.37, 0.14, 0.58), material)

	if options.scene == "environment":
		environment_fixture = load("res://environment_fixture.gd").new()
		environment_fixture.configure(self, environment)

	for i in range(int(options.lights)):
		var lamp := OmniLight3D.new()
		lamp.position = Vector3(
			((i * 37) % 257 / 256.0 - 0.5) * 3.0,
			((i * 97) % 257 / 256.0 - 0.5) * 2.6,
			1.6 + (i % 7) * 0.07
		)
		if options.scene in ["terrain", "combined"]:
			lamp.position = Vector3(lamp.position.x + 2.0, lamp.position.z + 0.4, lamp.position.y + 2.0)
		lamp.light_color = Color(0.87 + (i % 7) * 0.014, 0.83 + (i % 5) * 0.024, 0.76 + (i % 9) * 0.023)
		lamp.light_energy = 0.085
		lamp.light_size = 0.0
		lamp.omni_range = 6.5
		lamp.omni_attenuation = 1.0
		lamp.shadow_enabled = false
		lamp.light_cull_mask = SCENE_CULL_MASK
		lamp.distance_fade_enabled = false
		viewport.add_child(lamp)
		lights.append(lamp)
		light_manifest.append({
			"index": i,
			"position": [lamp.position.x, lamp.position.y, lamp.position.z],
			"color": [lamp.light_color.r, lamp.light_color.g, lamp.light_color.b],
			"range": lamp.omni_range,
			"energy": lamp.light_energy,
			"roi_center_distance": lamp.position.length(),
			"cull_mask": lamp.light_cull_mask,
		})

func build_feature_scene() -> void:
	if options.scene in ["sun", "sun-shadow", "combined"]:
		var sun := DirectionalLight3D.new()
		sun.directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_4_SPLITS
		sun.directional_shadow_blend_splits = true
		sun.directional_shadow_max_distance = 20.0
		sun.directional_shadow_split_1 = 0.13
		sun.directional_shadow_split_2 = 0.27
		sun.directional_shadow_split_3 = 0.40
		if options.scene == "sun-shadow":
			# Stagger the receivers across cascade depths in the orthographic view.
			var panel := QuadMesh.new()
			panel.size = Vector2(0.90, 1.15)
			var blocker := BoxMesh.new()
			blocker.size = Vector3(0.27, 0.33, 0.19)
			for center in [Vector3(0.70, 0.45, 1.45), Vector3(1.85, 0.45, 3.80)]:
				add_mesh(panel, center, make_material(Color(0.54, 0.65, 0.72), 0.56, 0.0))
				var occluder := add_mesh(blocker, center + Vector3(-0.1, 0.06, 0.28), make_material(Color(0.58, 0.42, 0.31), 0.6, 0.0))
				occluder.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
		probe_light = sun
	elif options.scene == "omni-shadow":
		var lamp := OmniLight3D.new()
		lamp.omni_range = 8.0
		if options.get("omni_dual_paraboloid", false):
			lamp.omni_shadow_mode = OmniLight3D.SHADOW_DUAL_PARABOLOID
		lamp.position = Vector3(-2.0, 1.5, 2.5)
		probe_light = lamp
	elif options.scene == "spot-shadow":
		var spot := SpotLight3D.new()
		spot.spot_range = 8.0
		spot.spot_angle = 60.0
		spot.position = Vector3(-2.0, 1.5, 3.0)
		probe_light = spot
	if probe_light != null:
		probe_light.light_energy = 1.4 if probe_light is DirectionalLight3D else 4.0
		probe_light.shadow_enabled = options.scene != "sun"
		if options.get("soft_shadows", false):
			if probe_light is DirectionalLight3D:
				probe_light.light_angular_distance = 1.5
			else:
				probe_light.light_size = 0.12
		viewport.add_child(probe_light)
		if probe_light is DirectionalLight3D:
			probe_light.look_at(Vector3(1.0, -0.55, -0.28) if options.scene == "combined" else Vector3(0.55, -0.35, -1.0))
		elif probe_light is SpotLight3D:
			probe_light.look_at(Vector3.ZERO)
	if options.get("two_suns", false):
		var fill := DirectionalLight3D.new()
		fill.light_color = Color(0.30, 0.52, 0.96)
		fill.light_energy = 0.55
		fill.shadow_enabled = true
		viewport.add_child(fill)
		fill.look_at(Vector3(-0.85, 0.62, -1.0))
	if options.scene in ["terrain", "combined"]:
		var fixture_script = load("res://raw_terrain_fixture.gd" if options.get("raw_terrain", false) else "res://terrain_fixture.gd")
		terrain_fixture = fixture_script.new()
		terrain_setup_error = terrain_fixture.call("setup", viewport, viewport.get_camera_3d(), SCENE_CULL_MASK)

func make_material(color: Color, roughness: float, metallic: float) -> StandardMaterial3D:
	var material := StandardMaterial3D.new()
	material.albedo_color = color
	material.roughness = roughness
	material.metallic = metallic
	material.diffuse_mode = BaseMaterial3D.DIFFUSE_BURLEY
	material.specular_mode = BaseMaterial3D.SPECULAR_SCHLICK_GGX
	return material

func add_mesh(mesh: Mesh, position: Vector3, material: Material) -> MeshInstance3D:
	var node := MeshInstance3D.new()
	node.mesh = mesh
	node.material_override = material
	node.position = position
	node.layers = SCENE_CULL_MASK
	node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	viewport.add_child(node)
	return node

func draw_frame() -> Dictionary:
	var serial := submissions
	submissions += 1
	rd.capture_timestamp(SUBMIT_PREFIX + str(serial))
	RenderingServer.force_draw(false)
	return read_profile()

func read_profile() -> Dictionary:
	var count := rd.get_captured_timestamps_count()
	if count <= 0:
		return {}
	var serial := -1
	var serial_index := -1
	var begin := -1
	var end := -1
	var markers := {}
	var track_this_packet := false
	if track_probe_capture:
		var frame := rd.get_captured_timestamps_frame()
		track_this_packet = frame > last_probe_profile_frame
		last_probe_profile_frame = maxi(frame, last_probe_profile_frame)
	for index in range(count):
		var name := rd.get_captured_timestamp_name(index)
		if track_this_packet:
			if name == "Forward Reflection Probe Capture":
				forward_probe_captures += 1
			elif name.begins_with("Post-Process ReflectionProbe, Step "):
				probe_filter_steps += 1
		if name.begins_with(SUBMIT_PREFIX):
			if serial >= 0:
				return {}
			serial = int(name.trim_prefix(SUBMIT_PREFIX))
			serial_index = index
		elif name == begin_marker:
			if begin >= 0:
				return {}
			begin = index
		elif name == end_marker:
			end = index
		elif begin >= 0 and end < 0 and name in PROFILE_NAMES:
			markers[name] = index
	if serial <= last_observed_serial or serial_index < 0 or begin <= serial_index or end <= begin:
		return {}
	var gpu_begin := rd.get_captured_timestamp_gpu_time(begin)
	var gpu_end := rd.get_captured_timestamp_gpu_time(end)
	var cpu_begin := rd.get_captured_timestamp_cpu_time(begin)
	var cpu_end := rd.get_captured_timestamp_cpu_time(end)
	if gpu_end <= gpu_begin or cpu_end < cpu_begin:
		return {}
	var submit_cpu := rd.get_captured_timestamp_cpu_time(serial_index)
	var submit_gap := -1 if last_observed_submit_cpu < 0 else submit_cpu - last_observed_submit_cpu
	last_observed_submit_cpu = submit_cpu
	last_observed_serial = serial
	var marker_ns := {}
	for name in markers:
		marker_ns[name] = rd.get_captured_timestamp_gpu_time(int(markers[name])) - gpu_begin
	var path := "unknown"
	var segments := {}
	if valid_sequence(marker_ns, ["Prepare Depth for SSAO/SSIL", "Process SSAO", "Pre Opaque Render"]):
		segments["prepare_depth_ns"] = int(marker_ns["Process SSAO"]) - int(marker_ns["Prepare Depth for SSAO/SSIL"])
		# SSCS/SSR, when enabled alongside SSAO, also run before Pre Opaque Render.
		var end_ao := "Process SSCS" if marker_ns.has("Process SSCS") else "Pre Opaque Render"
		segments["ssao_ns"] = int(marker_ns[end_ao]) - int(marker_ns["Process SSAO"])
	var deferred := ["Deferred GBuffer", "Deferred Lighting", "Deferred Opaque End"]
	var forward := ["Forward Opaque", "Forward Opaque End"]
	if valid_sequence(marker_ns, deferred) and not marker_ns.has(forward[0]):
		path = "deferred"
		segments["gbuffer_ns"] = int(marker_ns[deferred[1]]) - int(marker_ns[deferred[0]])
		segments["lighting_ns"] = int(marker_ns[deferred[2]]) - int(marker_ns[deferred[1]])
	elif valid_sequence(marker_ns, forward) and not marker_ns.has(deferred[0]):
		path = "forward"
		segments["forward_opaque_ns"] = int(marker_ns[forward[1]]) - int(marker_ns[forward[0]])
	elif marker_ns.has("Render Opaque Pass") and not marker_ns.has(deferred[0]) and not marker_ns.has(forward[0]):
		path = "forward_legacy"
		for next in ["Process Post Opaque Compositor Effects", "Render 3D Transparent Pass", "< Render 3D Scene"]:
			if valid_sequence(marker_ns, ["Render Opaque Pass", next]):
				segments["legacy_opaque_to_next_marker_ns"] = int(marker_ns[next]) - int(marker_ns["Render Opaque Pass"])
				break
	return {
		"submit_serial": serial, "capture_index": rd.get_captured_timestamps_frame(),
		"submit_query_index": serial_index, "viewport_query_indices": [begin, end], "gpu_begin_ns": gpu_begin, "gpu_end_ns": gpu_end,
		"cpu_submit_marker_us": submit_cpu, "cpu_submit_gap_us": submit_gap,
		"cpu_begin_us": cpu_begin, "cpu_end_us": cpu_end, "gpu_ns": gpu_end - gpu_begin,
		"cpu_us": cpu_end - cpu_begin, "marker_start_ns": marker_ns, "segments": segments, "path": path,
	}

func valid_sequence(markers: Dictionary, names: Array) -> bool:
	var previous := -1
	for name in names:
		if not markers.has(name) or int(markers[name]) <= previous:
			return false
		previous = int(markers[name])
	return true

func record_timings() -> Dictionary:
	var raw := FileAccess.open(output.path_join("frames.jsonl"), FileAccess.WRITE)
	if raw == null:
		return {"failure": "Cannot open raw frame output"}
	var target := int(options.frames)
	var warmup := int(options.warmup)
	var paths := {}
	var samples: Array[Dictionary] = []
	var steady_memory := -1
	var sampled_peak_memory := 0
	var batch_size := int(options.get("timing_batch_size", 128))
	while submissions < warmup + target + 120 and samples.size() < target:
		if submissions > 0 and submissions % batch_size == 0:
			await get_tree().process_frame
		if submissions == warmup:
			steady_memory = rd.get_memory_usage(RenderingDevice.MEMORY_TOTAL)
		var sample := draw_frame()
		sampled_peak_memory = maxi(sampled_peak_memory, rd.get_memory_usage(RenderingDevice.MEMORY_TOTAL))
		if sample.is_empty() or int(sample.submit_serial) < warmup:
			continue
		paths[sample.path] = int(paths.get(sample.path, 0)) + 1
		sample["yield_before_submit"] = int(sample.submit_serial) > 0 and int(sample.submit_serial) % batch_size == 0
		samples.append(sample)
	for sample in samples:
		raw.store_line(JSON.stringify(sample))
	raw.close()
	var result := {
		"path_counts": paths, "samples": samples.size(), "submissions": submissions,
		"rd_peak_after_submit_bytes": sampled_peak_memory,
		"timing_batch_size": batch_size,
		"rd_memory_at_warmup_bytes": steady_memory,
		"rd_memory_at_end_bytes": rd.get_memory_usage(RenderingDevice.MEMORY_TOTAL),
	}
	if samples.size() != target:
		result["failure"] = "Captured %d of %d distinct Vulkan submissions" % [samples.size(), target]
	return result

func capture_hdr() -> Dictionary:
	probe.image = null
	probe.failure = ""
	probe.armed = true
	var serial := submissions
	var captured_frame := {}
	for i in range(26):
		await get_tree().process_frame
		var sample := draw_frame()
		if not sample.is_empty() and int(sample.submit_serial) == serial:
			captured_frame = sample
		if not probe.failure.is_empty():
			return {"failure": probe.failure}
		if probe.image != null and not captured_frame.is_empty():
			return {"image": probe.image, "frame": captured_frame}
	return {"failure": "Timed out waiting for HDR readback and the matching profile"}

func record_images(roi: Array) -> Dictionary:
	for i in range(int(options.warmup)):
		await get_tree().process_frame
		draw_frame()
	var capture := await capture_hdr()
	if capture.has("failure"):
		return capture
	var image: Image = capture.image
	if image.save_exr(output.path_join("linear-hdr.exr")) != OK:
		return {"failure": "Could not save the linear EXR capture"}
	image.convert(Image.FORMAT_RGBAF)
	var buffer := FileAccess.open(output.path_join("linear-hdr.rgba32f"), FileAccess.WRITE)
	if buffer == null:
		return {"failure": "Could not open the linear RGBA32F capture"}
	buffer.store_buffer(image.get_data())
	buffer.close()
	var preview := viewport.get_texture().get_image()
	if preview == null or preview.save_png(output.path_join("preview.png")) != OK:
		return {"failure": "Could not save the rendered PNG preview"}
	var result := {
		"capture_frame": capture.frame, "image_size": [image.get_width(), image.get_height()],
		"roi_all_lights": roi_luma(image, roi), "hdr_stage": "post_transparent_pre_tonemap",
	}
	if combined_probe != null:
		var mask := combined_probe.reflection_mask
		combined_probe.reflection_mask = 0
		var control := await measure_feature(image, capture.frame.path, "combined-probe", 3000)
		combined_probe.reflection_mask = mask
		if control.has("failure"):
			return control
		result["combined_probe_evidence"] = {"forward_capture_markers": forward_probe_captures, "filter_steps": probe_filter_steps,
			"mask_control": control, "ssr_ready_in_capture": capture.frame.marker_start_ns.has("SSR Result Ready")}
		for i in 32:
			await get_tree().process_frame
			draw_frame()
	if options.get("ssao", false):
		var environment := viewport.find_world_3d().environment
		environment.ssao_enabled = false
		var control := await measure_feature(image, capture.frame.path, "ssao", 3000)
		environment.ssao_enabled = true
		if control.has("failure"):
			return control
		result["ssao_control"] = control
	if environment_fixture != null:
		var controls: Dictionary = await environment_fixture.capture_controls(self, image, capture.frame.path)
		if controls.has("failure"):
			return controls
		result.merge(controls)
	if probe_light != null:
		var shadowed := probe_light.shadow_enabled
		if shadowed:
			probe_light.shadow_enabled = false
		else:
			probe_light.visible = false
		var control := await measure_feature(image, capture.frame.path, "shadow" if shadowed else "directional")
		probe_light.visible = true
		probe_light.shadow_enabled = shadowed
		if control.has("failure"):
			return control
		result["light_control"] = control
		if options.get("contact_shadows", false):
			probe_light.shadow_contact_shadows_allow = false
			var contact := await measure_feature(image, capture.frame.path, "contact")
			probe_light.shadow_contact_shadows_allow = true
			if contact.has("failure"):
				return contact
			result["contact_control"] = contact
	if terrain_fixture != null:
		terrain_fixture.call("set_terrain_visible", false)
		var control := await measure_feature(image, capture.frame.path, "terrain")
		terrain_fixture.call("set_terrain_visible", true)
		if control.has("failure"):
			return control
		result["terrain_control"] = control
		if options.scene == "combined":
			terrain_fixture.call("set_cast_shadows", false)
			var caster_control := await measure_feature(image, capture.frame.path, "terrain-caster")
			terrain_fixture.call("set_cast_shadows", true)
			if caster_control.has("failure"):
				return caster_control
			result["terrain_cast_control"] = caster_control
	if not bool(options.verify_lights):
		return result
	for lamp in lights:
		lamp.hide()
	var dark := await capture_hdr()
	if dark.has("failure"):
		return dark
	var ambient := roi_luma(dark.image, roi)
	var verified := 0
	var response_sum := 0.0
	for lamp in lights:
		lamp.show()
		var single := await capture_hdr()
		if single.has("failure"):
			return single
		if single.frame.path != capture.frame.path:
			return {"failure": "Actual path changed during the single-light ROI check"}
		var response := roi_luma(single.image, roi) - ambient
		var index := verified
		lamp.hide()
		if response <= LIGHT_RESPONSE_MIN:
			return {"failure": "Omni %d did not raise linear ROI luminance (%f)" % [index, response]}
		light_manifest[index]["roi_luma_delta"] = response
		response_sum += response
		verified += 1
	if dark.frame.path != capture.frame.path:
		return {"failure": "Actual path changed during the all-lights-off ROI check"}
	var actual_delta := float(result.roi_all_lights) - ambient
	var additivity_error := absf(actual_delta - response_sum)
	if additivity_error > maxf(0.004, response_sum * 0.02):
		return {"failure": "All-lights ROI response %f differs from single-light sum %f" % [actual_delta, response_sum]}
	result["roi_additivity_error"] = additivity_error
	result["roi_dark"] = ambient
	result["roi_verified_lights"] = verified
	return result

# This control capture is outside timed frames. Sampling a regular grid also
# catches an empty shadow atlas or an indirect terrain draw with zero instances.
func measure_feature(reference: Image, path: String, feature: String, path_warmup_ms: int = 0) -> Dictionary:
	for i in 8:
		await get_tree().process_frame
		draw_frame()
	var control := await capture_hdr()
	var deadline := Time.get_ticks_msec() + path_warmup_ms
	var cold_captures := 0
	while not control.has("failure") and path == "deferred" and control.frame.path == "forward" and Time.get_ticks_msec() < deadline:
		# A mode switch can request a new asynchronous geometry PSO. Keep each
		# observed cold capture separate from the stable feature comparison.
		cold_captures += 1
		await get_tree().process_frame
		draw_frame()
		control = await capture_hdr()
	if control.has("failure"):
		return control
	if control.frame.path != path:
		return {"failure": "%s control switched opaque path to %s" % [feature, control.frame.path], "cold_captures": cold_captures}
	var changed := 0
	var peak := 0.0
	var comparison: Image = control.image
	for y in range(2, reference.get_height(), 4):
		for x in range(2, reference.get_width(), 4):
			var a := reference.get_pixel(x, y)
			var b := comparison.get_pixel(x, y)
			var difference := maxf(absf(a.r - b.r), maxf(absf(a.g - b.g), absf(a.b - b.b)))
			if feature in ["shadow", "terrain-caster", "contact"]:
				difference = b.get_luminance() - a.get_luminance()
			peak = maxf(peak, difference)
			if difference > 0.004:
				changed += 1
	if changed < 8:
		return {"failure": "%s control changed only %d samples (peak %.6f)" % [feature, changed, peak]}
	var raw := FileAccess.open(output.path_join(feature + "-control.rgba32f"), FileAccess.WRITE)
	if raw == null:
		return {"failure": "Could not write %s control" % feature}
	raw.store_buffer(comparison.get_data())
	raw.close()
	return {"feature": feature, "sample_stride": 4, "changed_samples": changed, "peak": peak, "path": control.frame.path, "cold_captures": cold_captures}

func roi_luma(image: Image, roi: Array) -> float:
	var total := 0.0
	for y in range(int(roi[1]), int(roi[1]) + int(roi[3])):
		for x in range(int(roi[0]), int(roi[0]) + int(roi[2])):
			var pixel := image.get_pixel(x, y)
			total += pixel.r * 0.2126 + pixel.g * 0.7152 + pixel.b * 0.0722
	return total / (int(roi[2]) * int(roi[3]))

func write_json(name: String, payload: Dictionary) -> void:
	var file := FileAccess.open(output.path_join(name), FileAccess.WRITE)
	if file != null:
		file.store_string(JSON.stringify(payload, "\t") + "\n")
		file.close()

func fail(message: String) -> void:
	push_error("Deferred benchmark: " + message)
	get_tree().quit(1)
