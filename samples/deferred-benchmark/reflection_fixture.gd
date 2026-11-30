extends Node

const HDRReader = preload("res://ssao_fixture.gd").Probe
const RECEIVER := 1
const EXCLUDED := 2
const EMITTER_A := 4
const EMITTER_B := 8

class TraceReader extends HDRReader:
	const TRACE_SOURCE := """
#version 450
layout(local_size_x=8,local_size_y=8) in;
layout(set=0,binding=0) uniform sampler2D trace_data;
layout(set=0,binding=1) uniform sampler2D mip_data;
layout(set=0,binding=2,std430) writeonly buffer Samples { vec4 samples[]; };
layout(set=0,binding=3) uniform sampler2D normal_roughness;
layout(set=0,binding=4) uniform sampler2D material_ssr;
layout(set=0,binding=5) uniform sampler2D full_normal_roughness;
layout(push_constant,std430) uniform Settings { uint half_resolve; } settings;

float unpack_roughness(float encoded) {
	return min(encoded, 1.0-encoded) * (255.0/127.0);
}

float receiver_roughness(float roughness) {
	// The floor fixture uses these five literal values. Undo the prepass'
	// 7-bit quantization for the material roughness fade.
	const float cohorts[5] = float[5](0.04, 0.32, 0.60, 0.65, 0.70);
	for (int i=0; i<5; i++) {
		if (abs(roughness - cohorts[i]) <= (0.501/127.0)) {
			return cohorts[i];
		}
	}
	return roughness;
}

void main() {
	ivec2 p = ivec2(gl_GlobalInvocationID.xy), raw_size = textureSize(trace_data, 0);
	if (all(lessThan(p,raw_size))) {
		vec4 raw = texelFetch(trace_data,p,0);
		float mip = texelFetch(mip_data,p,0).r;
		float roughness = unpack_roughness(texelFetch(normal_roughness,p,0).a);
		samples[p.y*raw_size.x+p.x] = vec4(raw.a, mip, length(raw.rgb), roughness);
	}
	ivec2 size = textureSize(material_ssr, 0);
	if (any(greaterThanEqual(p,size))) return;
	vec2 uv = (vec2(p)+0.5) / vec2(size);
	float lod = settings.half_resolve == 1u ? 0.0 : textureLod(mip_data, uv, 0.0).r * 14.0;
	float alpha = textureLod(material_ssr, uv, lod).a;
	float roughness = receiver_roughness(unpack_roughness(texelFetch(full_normal_roughness,p,0).a));
	float fade = smoothstep(0.0,1.0,1.0-clamp((roughness-0.6)/(0.7-0.6),0.0,1.0));
	samples[raw_size.x*raw_size.y + p.y*size.x+p.x] = vec4(alpha*fade, alpha, roughness, lod);
}
"""
	var trace_shader: RID
	var trace_pipeline: RID
	var ssr_sampler: RID
	var trace_buffer: RID
	var trace_uniforms: RID

	func _render_callback(kind: int, data: RenderData) -> void:
		var label := ticket
		super._render_callback(kind, data)
		if label.is_empty() or not error.is_empty():
			return
		var device := RenderingServer.get_rendering_device()
		var rb := data.get_render_scene_buffers() as RenderSceneBuffersRD
		record["has_trace"] = rb.has_texture(&"rb_ssr", &"ssr") and rb.has_texture(&"rb_ssr", &"mip_level") and rb.has_texture(&"forward_clustered", &"normal_roughness")
		record["half_resolve"] = rb.has_texture(&"rb_ssr", &"final")
		if not record.has_trace:
			return
		var trace := rb.get_texture_slice(&"rb_ssr", &"ssr", 0, 0, 1, 1)
		var mip := rb.get_texture_slice(&"rb_ssr", &"mip_level", 0, 0, 1, 1)
		var full_normal := rb.get_texture(&"forward_clustered", &"normal_roughness")
		var normal := rb.get_texture(&"rb_ssr", &"normal_roughness") if record.half_resolve else full_normal
		var material_ssr := rb.get_texture(&"rb_ssr", &"final") if record.half_resolve else rb.get_texture(&"rb_ssr", &"ssr")
		var size := rb.get_texture_slice_size(&"rb_ssr", &"ssr", 0)
		var full_size := rb.get_internal_size()
		var width := size.x
		var height := size.y
		if not trace_shader.is_valid():
			var source := RDShaderSource.new()
			source.source_compute = TRACE_SOURCE.strip_edges()
			var spirv := device.shader_compile_spirv_from_source(source)
			if not spirv.compile_error_compute.is_empty():
				error = spirv.compile_error_compute
				return
			trace_shader = device.shader_create_from_spirv(spirv)
			trace_pipeline = device.compute_pipeline_create(trace_shader)
			var filtered := RDSamplerState.new()
			filtered.min_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
			filtered.mag_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
			filtered.mip_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
			ssr_sampler = device.sampler_create(filtered)
		trace_buffer = device.storage_buffer_create((width * height + full_size.x * full_size.y) * 16)
		var bindings: Array[RDUniform] = []
		for texture in [trace, mip]:
			var binding := RDUniform.new()
			binding.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
			binding.binding = bindings.size()
			binding.add_id(sampler)
			binding.add_id(texture)
			bindings.append(binding)
		var out := RDUniform.new()
		out.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
		out.binding = 2
		out.add_id(trace_buffer)
		bindings.append(out)
		var normal_binding := RDUniform.new()
		normal_binding.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
		normal_binding.binding = 3
		normal_binding.add_id(sampler)
		normal_binding.add_id(normal)
		bindings.append(normal_binding)
		for texture in [material_ssr, full_normal]:
			var binding := RDUniform.new()
			binding.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
			binding.binding = bindings.size()
			binding.add_id(ssr_sampler if binding.binding == 4 else sampler)
			binding.add_id(texture)
			bindings.append(binding)
		trace_uniforms = device.uniform_set_create(bindings, trace_shader, 0)
		if not trace_uniforms.is_valid():
			error = "Unable to bind SSR trace/mip textures"
			device.free_rid(trace_buffer)
			trace_buffer = RID()
			return
		var commands := device.compute_list_begin()
		device.compute_list_bind_compute_pipeline(commands, trace_pipeline)
		device.compute_list_bind_uniform_set(commands, trace_uniforms, 0)
		var settings := PackedInt32Array([int(record.half_resolve)]).to_byte_array()
		device.compute_list_set_push_constant(commands, settings, settings.size())
		device.compute_list_dispatch(commands, ceili(full_size.x/8.0), ceili(full_size.y/8.0), 1)
		device.compute_list_end()
		record.trace_size = [width,height]
		record.trace_file = label + "_trace.bin"
		record.effective_file = label + "_ssr_effective.bin"

	func save() -> void:
		super.save()
		if not trace_buffer.is_valid():
			return
		var device := RenderingServer.get_rendering_device()
		var pixels := device.buffer_get_data(trace_buffer)
		device.free_rid(trace_uniforms)
		device.free_rid(trace_buffer)
		trace_buffer = RID()
		var raw_bytes: int = record.trace_size[0] * record.trace_size[1] * 16
		var effective_bytes: int = record.size[0] * record.size[1] * 16
		var file := FileAccess.open(directory.path_join(record.trace_file), FileAccess.WRITE)
		var effective := FileAccess.open(directory.path_join(record.effective_file), FileAccess.WRITE)
		if file == null or effective == null or pixels.size() != raw_bytes + effective_bytes:
			error = "Incomplete SSR trace/mip sample " + str(record.trace_file)
			return
		file.store_buffer(pixels.slice(0,raw_bytes))
		effective.store_buffer(pixels.slice(raw_bytes))

	func release() -> void:
		var device := RenderingServer.get_rendering_device()
		for resource in [trace_pipeline, trace_shader, ssr_sampler]:
			if resource.is_valid():
				device.free_rid(resource)
		trace_pipeline = RID()
		trace_shader = RID()
		ssr_sampler = RID()
		super.release()

var views: Dictionary = {}
var records: Dictionary = {}
var failure := ""
var directory := ""
var rd: RenderingDevice
var timing := false
var ssr_fixture := false
var eviction := false
var atlas_resize := false
var timing_rows: Array = []

func material(roughness: float, metallic: float) -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.78, 0.78, 0.78)
	mat.roughness = roughness
	mat.metallic = metallic
	return mat

func box(parent: Node, pos: Vector3, dimensions: Vector3, mat: Material, mask: int) -> MeshInstance3D:
	var mesh := BoxMesh.new()
	mesh.size = dimensions
	var node := MeshInstance3D.new()
	node.mesh = mesh
	node.material_override = mat
	node.layers = mask
	node.position = pos
	parent.add_child(node)
	return node

func make_probe(view: Dictionary, number: int, color: Color, offset := 0.0) -> Dictionary:
	var viewport: SubViewport = view.viewport
	var emitter := StandardMaterial3D.new()
	emitter.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	emitter.cull_mode = BaseMaterial3D.CULL_DISABLED
	emitter.albedo_color = color
	var mask := EMITTER_A if number == 0 else EMITTER_B
	var center := Vector3(offset + (-0.65 if number == 0 else 0.8), 0, 1)
	# Only this probe's camera can see its emissive room. The game camera excludes both.
	var room := box(viewport, center, Vector3(5.5, 5.5, 5.5), emitter, mask)
	var panel := emitter.duplicate() as StandardMaterial3D
	panel.albedo_color = color.lightened(0.24)
	box(room, Vector3(0.65,0,2.68), Vector3(0.85,2.5,0.06), panel, mask)
	var probe := ReflectionProbe.new()
	probe.position = center
	probe.size = Vector3(7.2, 5, 7)
	probe.cull_mask = mask
	probe.reflection_mask = RECEIVER
	probe.interior = true
	probe.ambient_mode = ReflectionProbe.AMBIENT_DISABLED
	probe.blend_distance = 1.5
	probe.max_distance = 12.0
	viewport.add_child(probe)
	return {"node":probe, "room":room, "emitter":emitter}

func make_view(id: String) -> void:
	var vp := SubViewport.new()
	vp.size = Vector2i(1920, 1080) if timing else Vector2i(192, 120)
	vp.own_world_3d = true
	vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	add_child(vp)
	RenderingServer.viewport_set_measure_render_time(vp.get_viewport_rid(), true)
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.017,0.018,0.019)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.15,0.15,0.15)
	env.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	var world := WorldEnvironment.new()
	world.environment = env
	var reader: CompositorEffect
	if not timing:
		reader = TraceReader.new() if ssr_fixture else HDRReader.new()
		reader.directory = directory
		reader.effect_callback_type = CompositorEffect.EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
		var compositor := Compositor.new()
		compositor.compositor_effects = [reader]
		world.compositor = compositor
	vp.add_child(world)
	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = 5.0
	camera.position = Vector3(0,0,8)
	camera.cull_mask = RECEIVER | EXCLUDED
	vp.add_child(camera)
	camera.make_current()
	if atlas_resize:
		views[id] = {"viewport":vp, "env":env, "reader":reader, "camera":camera}
		make_atlas_resize_geometry(views[id])
		return
	if ssr_fixture:
		make_ssr_geometry(vp,camera,id)
		if timing:
			add_timing_lights(vp)
		views[id] = {"viewport":vp, "env":env, "reader":reader, "camera":camera}
		return
	var custom_shader := Shader.new()
	custom_shader.code = "shader_type spatial; void fragment(){ALBEDO=vec3(0.78); METALLIC=0.8; ROUGHNESS=0.28;} void light(){DIFFUSE_LIGHT += ATTENUATION * LIGHT_COLOR * max(dot(NORMAL,LIGHT),0.0);}"
	var custom := ShaderMaterial.new()
	custom.shader = custom_shader
	var receiver_materials: Array[Material] = []
	for index in range(6):
		var receiver: Material
		match index:
			0: receiver = material(0.08, 1.0)
			1: receiver = material(0.42, 1.0)
			2: receiver = material(0.72, 1.0)
			3: receiver = material(0.30, 0.0)
			4: receiver = custom
			5: receiver = material(0.08, 1.0)
		receiver_materials.append(receiver)
	var glass := material(0.11, 0.0)
	glass.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	glass.albedo_color = Color(0.72,0.90,0.85,0.35)
	var offsets := [0.0,20.0] if eviction else [0.0]
	for offset in offsets:
		for index in range(receiver_materials.size()):
			box(vp, Vector3(offset - 2.75 + index*1.1,0,0), Vector3(0.95,1.65,0.25),
				receiver_materials[index], EXCLUDED if index == 5 else RECEIVER)
		box(vp, Vector3(offset,0.85,0.45), Vector3(4.8,0.75,0.07), glass, RECEIVER)
	if timing:
		add_timing_lights(vp)
	views[id] = {"viewport":vp, "env":env, "reader":reader, "camera":camera}

func make_atlas_resize_geometry(view: Dictionary) -> void:
	var viewport: SubViewport = view.viewport
	var env: Environment = view.env
	env.background_color = Color.BLACK
	# Keep material specular occlusion from zeroing the probe. Since the
	# probe is interior, its capture does not inherit this main-view ambient.
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.68,0.68,0.68)
	env.ambient_light_energy = 0.65
	var camera: Camera3D = view.camera
	camera.position = Vector3(0,0,2.9)
	camera.projection = Camera3D.PROJECTION_PERSPECTIVE
	camera.fov = 88.0
	box(viewport,Vector3(0,0,-0.06),Vector3(9.2,5.65,0.12),material(0.06,1),RECEIVER)
	# This wall and its local lights exist only in the probe capture.
	var wall := material(0.83,0)
	wall.emission_enabled = true
	wall.emission = Color(0.25,0.16,0.10)
	wall.emission_energy_multiplier = 0.25
	box(viewport,Vector3(0,0,3.16),Vector3(6.4,6.4,0.18),wall,EMITTER_A)
	var lights: Array[OmniLight3D] = []
	for position in [Vector3(1.98,1.98,2.62), Vector3(-2.13,-1.97,2.64)]:
		var light := OmniLight3D.new()
		light.position = position
		light.layers = EMITTER_A
		light.light_cull_mask = EMITTER_A
		light.light_energy = 0.0
		light.omni_range = 1.35
		viewport.add_child(light)
		lights.append(light)
	view.lights = lights

func add_timing_lights(vp: SubViewport) -> void:
	var lights := int(OS.get_environment("REFLECTION_LIGHTS"))
	if lights == 0:
		return
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-35,-12,0)
	vp.add_child(sun)
	if lights == 64:
		for i in range(64):
			var light := OmniLight3D.new()
			light.position = Vector3(-3.5 + (i % 8), -2.5 + floori(i/8.0)*0.7, 2.0)
			light.omni_range = 3.4
			light.light_energy = 0.28
			vp.add_child(light)

func make_ssr_geometry(vp: SubViewport, camera: Camera3D, id: String) -> void:
	camera.projection = Camera3D.PROJECTION_PERSPECTIVE
	camera.fov = 50
	camera.position = Vector3(0,2.5,6.2)
	camera.look_at(Vector3(0,0.45,-0.3))
	for index in range(5):
		var roughness: float = [0.04,0.32,0.60,0.65,0.70][index]
		box(vp, Vector3(-3.2+index*1.6,-0.11,0), Vector3(1.59,0.22,8.0), material(roughness,1), RECEIVER)
	var reflector := StandardMaterial3D.new()
	reflector.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	reflector.albedo_color = Color(0.75,0.08,0.04) if id == "A" else Color(0.04,0.12,0.75)
	box(vp, Vector3(0,1.0,-1.5), Vector3(2.1,2.0,0.4), reflector, RECEIVER)
	var stripe := StandardMaterial3D.new()
	stripe.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	stripe.albedo_color = Color(0.75,0.73,0.12)
	box(vp, Vector3(0.6,1.25,-1.25), Vector3(0.2,1.4,0.1), stripe, RECEIVER)

func ssr_stages() -> void:
	await warm_route()
	await capture("ssr_off")
	for id in views:
		views[id].env.ssr_enabled = true
		views[id].env.ssr_max_steps = 128
		views[id].env.ssr_depth_tolerance = 0.3
	await capture("ssr_first")
	await advance(36)
	await capture("ssr_only")
	await capture("ssr_only_repeat")
	for id in views:
		views[id].first = make_probe(views[id], 0, Color(0.04,0.85,0.15) if id == "A" else Color(0.85,0.6,0.05))
	await advance(40)
	await capture("ssr_and_probe")
	for id in views:
		views[id].env.ssr_enabled = false
	await advance(20)
	await capture("probe_only")
	views.B.env.ssr_enabled = true
	views.B.camera.position.x = 1.2
	views.B.camera.look_at(Vector3(0.3,0.5,-0.3))
	await advance(28)
	await capture("ssr_moved_B")
	views.B.env.ssr_enabled = false
	await advance(12)
	await capture("ssr_moved_B_off")
	views.B.first.node.hide()
	await advance(12)
	await capture("ssr_moved_B_no_probe")
	if OS.get_environment("REFLECTION_SSR_LIFECYCLE") == "1":
		views.B.first.node.show()
		views.B.env.ssr_enabled = true
		await advance(28)
		await ssr_lifecycle()

func ssr_lifecycle() -> void:
	# Resize recreates the backing attachments. A keeps its old size and
	# unmodified SSR/off state while B's resources and camera change.
	var view: Dictionary = views.B
	view.viewport.size = Vector2i(193,121)
	await capture("odd_first")
	await advance(36)
	await capture("odd_warm")
	var previous: Camera3D = view.camera
	var next := Camera3D.new()
	next.projection = Camera3D.PROJECTION_PERSPECTIVE
	next.fov = previous.fov
	next.cull_mask = previous.cull_mask
	next.position = Vector3(-2.5, 2.5, 6.2)
	view.viewport.add_child(next)
	next.look_at(Vector3(0,0.45,-0.3))
	next.make_current()
	view.camera = next
	await capture("cut_first")
	await advance(28)
	await capture("cut_warm")
	if OS.get_environment("REFLECTION_SSR_HALF") == "1":
		# A 1-wide output never renders. Use 0.5x bilinear for a 1-wide internal target.
		view.viewport.size = Vector2i(2,242)
		view.viewport.scaling_3d_scale = 0.5
		await capture("half_axis_one")
		view.viewport.size = Vector2i(193,121)
		view.viewport.scaling_3d_scale = 1.0
		await capture("half_recover_first")
		await advance(32)
		await capture("half_recovered")
	view.viewport.transparent_bg = true
	await capture("transparent_off")
	view.viewport.transparent_bg = false
	await advance(32)
	await capture("transparent_restored")

func advance(count: int) -> void:
	for _frame in range(count):
		await get_tree().process_frame
		RenderingServer.force_draw(false)

func names() -> Array[String]:
	var result: Array[String] = []
	for index in rd.get_captured_timestamps_count():
		result.append(rd.get_captured_timestamp_name(index))
	return result

func reflection_faces(markers: Array[String]) -> Array:
	var faces: Array = []
	var face_index := -1
	for marker in markers:
		if marker.begins_with("Render ReflectionProbe, Face "):
			face_index = faces.size()
			faces.append({"face":int(marker.trim_prefix("Render ReflectionProbe, Face ")), "opaque":[]})
		elif marker.begins_with("vp_begin_") or marker.begins_with("Post-Process ReflectionProbe, Step "):
			face_index = -1
		elif face_index >= 0 and marker in ["Forward Opaque", "Forward Opaque End", "Deferred GBuffer", "Deferred Lighting", "Deferred Opaque End"]:
			faces[face_index].opaque.append(marker)
	return faces

func capture(stage: String) -> void:
	if not failure.is_empty():
		return
	var pending := views.keys()
	var eviction_transition := eviction and stage in ["blue_first", "red_retry_first", "blue_retry_first"]
	var observed_faces: Dictionary = {}
	for id in pending:
		var reader = views[id].reader
		reader.record = {}
		reader.ticket = stage + "_" + id
	for frame in range(48):
		await get_tree().process_frame
		rd.capture_timestamp("submit_" + stage + "_" + str(frame))
		RenderingServer.force_draw(false)
		var markers := names()
		if eviction_transition:
			track_eviction_faces(observed_faces, markers, stage)
		for id in pending.duplicate():
			var reader = views[id].reader
			if not reader.error.is_empty():
				failure = reader.error
				return
			var rid: int = views[id].viewport.get_viewport_rid().get_id()
			var key: String = stage + "_" + id
			var begin := markers.find("vp_begin_%d" % rid)
			var end := markers.find("vp_end_%d" % rid)
			var stamp := markers.find(key)
			if not reader.record.is_empty() and begin >= 0 and begin < stamp and stamp < end:
				var record: Dictionary = reader.record.duplicate()
				record.merge({"viewport":str(rid), "markers":markers.slice(begin, end+1),
					"profile_frame":rd.get_captured_timestamps_frame(),
					"output_size":[views[id].viewport.size.x,views[id].viewport.size.y],
					"reflection_faces":reflection_faces(markers),
					"reflection_capture_markers":markers.filter(func(label):
						return label.begins_with("Render ReflectionProbe, Face ") or label.begins_with("Post-Process ReflectionProbe, Step "))})
				if eviction:
					var view: Dictionary = views[id]
					record.camera_x = view.camera.position.x
					record.live_probes = {}
					for label in ["first", "second"]:
						if view.has(label) and is_instance_valid(view[label].node):
							var node: ReflectionProbe = view[label].node
							record.live_probes[label] = str(node.get_instance_id())
				records[key] = record
				pending.erase(id)
		if pending.is_empty():
			if eviction_transition:
				# Probe captures run before viewport culling, which queues the
				# newly visible probe. The six faces can arrive on the next frame.
				for followup in range(12):
					await get_tree().process_frame
					rd.capture_timestamp("submit_" + stage + "_followup_" + str(followup))
					RenderingServer.force_draw(false)
					track_eviction_faces(observed_faces, names(), stage)
				records[stage + "_A"].capture_followup = observed_faces.values()
			for view in views.values():
				view.reader.save()
				if not view.reader.error.is_empty():
					failure = view.reader.error
			return
	failure = "Missing per-viewport markers at " + stage + " for " + str(pending)

func track_eviction_faces(observed: Dictionary, markers: Array[String], stage: String) -> void:
	var submit := "submit_" + stage + "_"
	if not markers.any(func(label): return label.begins_with(submit)):
		return
	var faces := reflection_faces(markers)
	if not faces.is_empty():
		var frame := rd.get_captured_timestamps_frame()
		observed[frame] = {"profile_frame":frame, "faces":faces}

func warm_route() -> void:
	var deferred := int(ProjectSettings.get_setting("rendering/renderer/forward_plus/opaque_shading")) == 1
	if not deferred:
		await advance(12)
		return
	var deadline := Time.get_ticks_msec() + 45000
	while Time.get_ticks_msec() < deadline:
		await advance(1)
		var markers := names()
		var ready := true
		for view in views.values():
			var rid: int = view.viewport.get_viewport_rid().get_id()
			var begin := markers.find("vp_begin_%d" % rid)
			var end := markers.find("vp_end_%d" % rid)
			ready = ready and begin >= 0 and end > begin and markers.slice(begin,end).has("Deferred Opaque End")
		if ready:
			return
		OS.delay_msec(8)
	failure = "Deferred did not become ready for all selected viewports"

func profile() -> void:
	var tag := "reflection_timing_"
	var configured_frames := int(OS.get_environment("REFLECTION_FRAMES"))
	var view: Dictionary = views.A
	var rid: int = view.viewport.get_viewport_rid().get_id()
	var updating := OS.get_environment("REFLECTION_PROBE") == "update"
	var previous_submit_usec := -1
	for frame in range(configured_frames + 16):
		await get_tree().process_frame
		if updating and view.has("first"):
			view.first.emitter.albedo_color = Color(0.85,0.10 + float(frame % 12)*0.025,0.12)
		var before := Time.get_ticks_usec()
		rd.capture_timestamp(tag + str(frame))
		RenderingServer.force_draw(false)
		var duration := Time.get_ticks_usec() - before
		if frame < configured_frames:
			var row := {"frame":frame,"draw_submit_ms":duration/1000.0,"route":"unobserved"}
			if previous_submit_usec >= 0:
				row.wall_ms = (before-previous_submit_usec)/1000.0
			timing_rows.append(row)
		previous_submit_usec = before
		var markers := names()
		var begin := markers.find("vp_begin_%d" % rid)
		var end := markers.find("vp_end_%d" % rid)
		if begin < 0 or end <= begin:
			continue
		for i in range(begin-1,-1,-1):
			if not markers[i].begins_with(tag):
				continue
			var sample := int(markers[i].trim_prefix(tag))
			if sample >= 0 and sample < timing_rows.size():
				var route := markers.slice(begin,end)
				var row: Dictionary = timing_rows[sample]
				if route.has("Deferred GBuffer") and route.has("Deferred Lighting") and route.has("Deferred Opaque End"):
					row.route = "deferred"
				elif route.has("Forward Opaque") and route.has("Forward Opaque End"):
					row.route = "forward"
				row.ssr = route.has("Process SSR")
				row.reflection_faces = markers.filter(func(label): return label.begins_with("Render ReflectionProbe, Face ")).size()
				row.reflection_filters = markers.filter(func(label): return label.begins_with("Post-Process ReflectionProbe, Step ")).size()
				put_gpu_ms(row, "viewport_gpu_ms", begin, end)
				put_gpu_ms(row, "frame_gpu_ms", 0, markers.size()-1)
				put_stage_ms(row, "ssr_gpu_ms", route, begin, "Process SSR", "Pre Opaque Render")
				put_stage_ms(row, "forward_opaque_gpu_ms", route, begin, "Forward Opaque", "Forward Opaque End")
				put_stage_ms(row, "gbuffer_gpu_ms", route, begin, "Deferred GBuffer", "Deferred Lighting")
				put_stage_ms(row, "deferred_light_gpu_ms", route, begin, "Deferred Lighting", "Deferred Opaque End")
				var cpu := rd.get_captured_timestamp_cpu_time(end)-rd.get_captured_timestamp_cpu_time(begin)
				if cpu >= 0:
					row.viewport_cpu_ms = float(cpu)/1000.0
			break

func put_gpu_ms(row: Dictionary, label: String, first: int, last: int) -> void:
	if first < 0 or last <= first:
		return
	var start := rd.get_captured_timestamp_gpu_time(first)
	var stop := rd.get_captured_timestamp_gpu_time(last)
	if start > 0 and stop > start:
		row[label] = float(stop-start)/1000000.0

func put_stage_ms(row: Dictionary, label: String, route: Array[String], begin: int, first: String, last: String) -> void:
	var from := route.find(first)
	var to := route.find(last)
	if from >= 0 and to > from:
		put_gpu_ms(row, label, begin + from, begin + to)

func probe_stages() -> void:
	await warm_route()
	await capture("off")
	for id in views:
		views[id].first = make_probe(views[id], 0, Color(0.9,0.07,0.03) if id == "A" else Color(0.03,0.12,0.9))
	await capture("first_capture")
	await advance(40)
	await capture("published")
	await capture("published_repeat")
	for id in views:
		views[id].second = make_probe(views[id], 1, Color(0.04,0.85,0.15) if id == "A" else Color(0.9,0.6,0.03))
	await advance(40)
	await capture("overlap")
	for view in views.values():
		view.first.node.box_projection = true
		view.first.node.origin_offset = Vector3(0.35,0.1,0)
		view.first.node.blend_distance = 0
	await advance(40)
	await capture("box_only")
	for view in views.values():
		view.first.node.ambient_mode = ReflectionProbe.AMBIENT_COLOR
		view.first.node.ambient_color = Color(0.2,0.8,0.35)
		view.first.node.ambient_color_energy = 0.7
	await advance(40)
	await capture("box_ambient")
	for view in views.values():
		view.first.node.ambient_mode = ReflectionProbe.AMBIENT_ENVIRONMENT
	await advance(12)
	await capture("environment_ambient")
	views.B.first.node.update_mode = ReflectionProbe.UPDATE_ALWAYS
	views.B.first.emitter.albedo_color = Color(0.8,0.02,0.45)
	await capture("update_first")
	await advance(24)
	await capture("updated")
	views.B.first.node.queue_free()
	views.B.first.room.queue_free()
	views.B.erase("first")
	await advance(16)
	await capture("removed")
	views.B.first = make_probe(views.B, 0, Color(0.03,0.8,0.8))
	await capture("reuse_first")
	await advance(40)
	await capture("reused")

func eviction_stages() -> void:
	await warm_route()
	await capture("home_off")
	views.A.first = make_probe(views.A, 0, Color(0.9,0.07,0.03))
	await advance(40)
	await capture("red_published")
	# Keep the red ReflectionProbe and its atlas ownership alive while the
	# main camera leaves it outside the active world region.
	views.A.camera.position.x = 20.0
	await advance(12)
	await capture("remote_off")
	views.A.second = make_probe(views.A, 0, Color(0.03,0.12,0.9), 20.0)
	await capture("blue_first")
	await advance(40)
	await capture("blue_published")
	views.A.camera.position.x = 0.0
	await capture("red_retry_first")
	await advance(40)
	await capture("red_recovered")
	views.A.camera.position.x = 20.0
	await capture("blue_retry_first")
	await advance(40)
	await capture("blue_recovered")

func atlas_resize_stages() -> void:
	await warm_route()
	await capture("before_probe")
	var probe := ReflectionProbe.new()
	probe.size = Vector3(12,12,12)
	probe.cull_mask = EMITTER_A
	probe.reflection_mask = RECEIVER
	probe.interior = true
	probe.ambient_mode = ReflectionProbe.AMBIENT_DISABLED
	probe.blend_distance = 0
	views.A.viewport.add_child(probe)
	await advance(60)
	await capture("static_probe")
	probe.update_mode = ReflectionProbe.UPDATE_ALWAYS
	await advance(35)
	await capture("emissive_always")
	for light in views.A.lights:
		light.light_energy = 2.8
	await advance(16)
	await capture("always_light_on")
	for light in views.A.lights:
		light.light_energy = 0.0
	await advance(16)
	await capture("always_light_off")
	for light in views.A.lights:
		light.light_energy = 2.8
	await advance(16)
	await capture("always_light_restored")

func run() -> void:
	directory = OS.get_environment("REFLECTION_OUTPUT")
	rd = RenderingServer.get_rendering_device()
	RenderingServer.set_render_loop_enabled(false)
	timing = OS.get_environment("REFLECTION_PHASE") == "timing"
	ssr_fixture = OS.get_environment("REFLECTION_EFFECT") == "ssr"
	eviction = OS.get_environment("REFLECTION_PROBE_EVICTION") == "1"
	atlas_resize = OS.get_environment("REFLECTION_PROBE_RESIZE") == "1"
	if OS.get_environment("REFLECTION_REVERSE") == "1":
		make_view("B")
	make_view("A")
	if not timing and not eviction and not atlas_resize and not views.has("B"):
		make_view("B")
	if timing:
		var probe_mode := OS.get_environment("REFLECTION_PROBE")
		if ssr_fixture:
			views.A.env.ssr_enabled = probe_mode == "on"
			views.A.env.ssr_max_steps = 128
			views.A.env.ssr_depth_tolerance = 0.3
			if OS.get_environment("REFLECTION_SSR_TIMING_PROBE") == "1":
				views.A.first = make_probe(views.A, 0, Color(0.06,0.77,0.25))
		elif probe_mode != "off":
			views.A.first = make_probe(views.A, 0, Color(0.85,0.12,0.10))
			if probe_mode == "update":
				views.A.first.node.update_mode = ReflectionProbe.UPDATE_ALWAYS
		await advance(int(OS.get_environment("REFLECTION_WARMUP")))
		await profile()
	elif ssr_fixture:
		await ssr_stages()
	elif eviction:
		await eviction_stages()
	elif atlas_resize:
		await atlas_resize_stages()
	else:
		await probe_stages()
	var file := FileAccess.open(directory.path_join("manifest.json"), FileAccess.WRITE)
	file.store_string(JSON.stringify({"records":records, "timing":timing_rows, "failure":failure,
		"driver":RenderingServer.get_current_rendering_driver_name(), "adapter":rd.get_device_name(),
		"reflection_capacity":ProjectSettings.get_setting("rendering/reflections/reflection_atlas/reflection_count"),
		"initial_reflection_size":ProjectSettings.get_setting("rendering/reflections/reflection_atlas/reflection_size"),
		"opaque_shading":ProjectSettings.get_setting("rendering/renderer/forward_plus/opaque_shading")}, "\t"))
	for view in views.values():
		if is_instance_valid(view.reader):
			view.reader.release()
	get_tree().quit(0 if failure.is_empty() else 1)

func _ready() -> void:
	run.call_deferred()
