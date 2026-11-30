extends Node

# Every capture gets its own GPU timestamp inside its viewport markers.
class Probe extends CompositorEffect:
	const COPY := """
#version 450
layout(local_size_x=8,local_size_y=8) in;
layout(set=0,binding=0) uniform sampler2D hdr;
layout(set=0,binding=1) uniform sampler2D ao;
layout(set=0,binding=2) uniform sampler2D depth;
layout(set=0,binding=3) uniform sampler2D normals;
#ifdef HAS_INSTANCE
layout(set=0,binding=5) uniform usampler2D instance_data;
#endif
layout(set=0,binding=4,std430) writeonly buffer Samples { vec4 samples[]; };
void main() {
	ivec2 p=ivec2(gl_GlobalInvocationID.xy), size=textureSize(hdr,0);
	if(any(greaterThanEqual(p,size))) return;
	int i=3*(p.y*size.x+p.x);
	samples[i]=texelFetch(hdr,p,0);
	samples[i+1]=vec4(texelFetch(ao,p,0).r,texelFetch(depth,p,0).r,0,0);
	samples[i+2]=texelFetch(normals,p,0);
#ifdef HAS_INSTANCE
	samples[i+1].z=float(texelFetch(instance_data,p,0).y & 255u);
#endif
}
"""
	var directory: String
	var ticket := ""
	var record := {}
	var error := ""
	var reads_instance := false
	var pending_buffer: RID
	var pending_uniforms: RID
	var shader: RID
	var sampler: RID
	var pipeline: RID

	func _render_callback(_type: int, data: RenderData) -> void:
		if ticket.is_empty():
			return
		var label := ticket
		ticket = ""
		var rd := RenderingServer.get_rendering_device()
		rd.capture_timestamp(label)
		var rb := data.get_render_scene_buffers() as RenderSceneBuffersRD
		var size := rb.get_internal_size()
		var color := rb.get_color_layer(0)
		var has_ao := rb.has_texture(&"rb_ssao", &"final")
		var has_normal := rb.has_texture(&"forward_clustered", &"normal_roughness")
		var ao := rb.get_texture(&"rb_ssao", &"final") if has_ao else color
		var normal := rb.get_texture(&"forward_clustered", &"normal_roughness") if has_normal else color
		var has_instance := rb.has_texture(&"deferred_opaque", &"instance")
		if shader.is_valid() and reads_instance != has_instance:
			release()
			shader = RID()
		if not shader.is_valid():
			reads_instance = has_instance
			var source := RDShaderSource.new()
			source.source_compute = COPY.strip_edges().replace("#version 450", "#version 450\n#define HAS_INSTANCE") if reads_instance else COPY.strip_edges()
			var spirv := rd.shader_compile_spirv_from_source(source)
			if not spirv.compile_error_compute.is_empty():
				error = spirv.compile_error_compute
				return
			shader = rd.shader_create_from_spirv(spirv)
			pipeline = rd.compute_pipeline_create(shader)
			sampler = rd.sampler_create(RDSamplerState.new())
		var buffer := rd.storage_buffer_create(size.x * size.y * 48)
		var bindings: Array[RDUniform] = []
		for tex in [color, ao, rb.get_depth_layer(0), normal]:
			var u := RDUniform.new()
			u.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
			u.binding = bindings.size()
			u.add_id(sampler)
			u.add_id(tex)
			bindings.append(u)
		var out := RDUniform.new()
		out.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
		out.binding = 4
		out.add_id(buffer)
		bindings.append(out)
		if reads_instance:
			var model := RDUniform.new()
			model.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
			model.binding = 5
			model.add_id(sampler)
			model.add_id(rb.get_texture(&"deferred_opaque", &"instance"))
			bindings.append(model)
		var uniforms := rd.uniform_set_create(bindings, shader, 0)
		if not uniforms.is_valid():
			error = "Invalid diagnostic descriptors"
			rd.free_rid(buffer)
			return
		var cmd := rd.compute_list_begin()
		rd.compute_list_bind_compute_pipeline(cmd, pipeline)
		rd.compute_list_bind_uniform_set(cmd, uniforms, 0)
		rd.compute_list_dispatch(cmd, ceili(size.x / 8.0), ceili(size.y / 8.0), 1)
		rd.compute_list_end()
		var meta := {"size":[size.x,size.y],"ao_allocated":has_ao,"normal_allocated":has_normal,"instance_allocated":reads_instance,
			"ao_format":rd.texture_get_format(ao).format if has_ao else -1,
			"ao_rid":str(ao.get_id()) if has_ao else "", "file":label + ".bin"}
		pending_buffer = buffer
		pending_uniforms = uniforms
		record = meta

	func save() -> void:
		var rd := RenderingServer.get_rendering_device()
		var pixels := rd.buffer_get_data(pending_buffer)
		rd.free_rid(pending_uniforms)
		rd.free_rid(pending_buffer)
		pending_buffer = RID()
		var file := FileAccess.open(directory.path_join(record.file), FileAccess.WRITE)
		if file == null or pixels.size() != record.size[0] * record.size[1] * 48:
			error = "Incomplete diagnostic readback " + str(record.file)
			return
		file.store_buffer(pixels)

	func release() -> void:
		var rd := RenderingServer.get_rendering_device()
		for rid in [pipeline, sampler, shader]:
			if rid.is_valid():
				rd.free_rid(rid)

var directory: String
var rd: RenderingDevice
var views := {}
var records := {}
var failure := ""

func make_view(id: String, mirror: float) -> void:
	var vp := SubViewport.new()
	vp.size = Vector2i(160,112)
	vp.own_world_3d = true
	vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	add_child(vp)
	RenderingServer.viewport_set_measure_render_time(vp.get_viewport_rid(), true)
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.045,0.048,0.05)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.72,0.70,0.68)
	env.ambient_light_energy = 0.65
	env.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	env.ssao_radius = 0.75
	env.ssao_intensity = 3.0
	env.ssao_power = 1.5
	var world := WorldEnvironment.new()
	world.environment = env
	var probe := Probe.new()
	probe.directory = directory
	probe.effect_callback_type = CompositorEffect.EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	var compositor := Compositor.new()
	compositor.compositor_effects = [probe]
	world.compositor = compositor
	vp.add_child(world)
	var cam := Camera3D.new()
	cam.projection = Camera3D.PROJECTION_ORTHOGONAL
	cam.size = 4.8
	cam.position = Vector3(0,2.8,6.8)
	vp.add_child(cam)
	cam.look_at(Vector3(0,0.45,0))
	cam.make_current()
	var plain := StandardMaterial3D.new()
	plain.albedo_color = Color(0.75,0.68,0.61)
	var metal := StandardMaterial3D.new()
	metal.albedo_color = Color(0.6,0.67,0.7)
	metal.roughness = 0.74
	metal.metallic = 0.6
	var custom := shader_material("void light(){ DIFFUSE_LIGHT += ATTENUATION*LIGHT_COLOR*max(dot(NORMAL,LIGHT),0.0)/PI; }")
	var emission := shader_material("render_mode unshaded; void fragment(){ ALBEDO=vec3(0.6,0.15,0.8); }", false)
	box(vp, Vector3(0,-0.15,0),Vector3(8,0.3,6),plain)
	box(vp, Vector3(0,1.15,-1.45),Vector3(8,2.4,0.3),plain)
	box(vp, Vector3(-1.05*mirror,0.65,-0.35),Vector3(1.25,1.3,1.1),metal)
	box(vp, Vector3(0.32*mirror,0.53,-0.10),Vector3(1.4,1.06,1.05),custom)
	box(vp, Vector3(1.75*mirror,0.5,0.12),Vector3(0.7,1,0.8),emission)
	var sun := DirectionalLight3D.new()
	vp.add_child(sun)
	sun.rotation_degrees = Vector3(-54, -28,0)
	sun.light_energy = 1.6
	views[id] = {"vp":vp,"env":env,"probe":probe}

func shader_material(code: String, lit := true) -> ShaderMaterial:
	var shader := Shader.new()
	shader.code = "shader_type spatial; " + ("void fragment(){ALBEDO=vec3(0.40,0.58,0.56); ROUGHNESS=0.7; AO=UV.x; AO_LIGHT_AFFECT=0.35;} " if lit else "") + code
	var material := ShaderMaterial.new()
	material.shader = shader
	return material

func box(vp: SubViewport, pos: Vector3, size: Vector3, material: Material) -> void:
	var node := MeshInstance3D.new()
	var mesh := BoxMesh.new()
	mesh.size = size
	node.mesh = mesh
	node.material_override = material
	node.position = pos
	vp.add_child(node)

func capture(stage: String) -> void:
	if not failure.is_empty():
		return
	for id in views:
		var p: Probe = views[id].probe
		p.record = {}
		p.ticket = stage + "_" + str(id)
	var pending := views.keys()
	var profiles := {}
	var debug_names: Array[String] = []
	for frame in range(32):
		await get_tree().process_frame
		rd.capture_timestamp("submit_" + stage + "_" + str(frame))
		RenderingServer.force_draw(false)
		var names: Array[String] = []
		for index in rd.get_captured_timestamps_count():
			names.append(rd.get_captured_timestamp_name(index))
		if debug_names.is_empty() and not names.is_empty():
			debug_names = names
		for id in pending.duplicate():
			var p: Probe = views[id].probe
			if not p.error.is_empty():
				failure = p.error
				return
			var key := stage + "_" + str(id)
			var rid: int = views[id].vp.get_viewport_rid().get_id()
			var begin := names.find("vp_begin_%d" % rid)
			var end := names.find("vp_end_%d" % rid)
			var stamp := names.find(key)
			if stamp >= 0:
				debug_names = names
			if begin >= 0 and begin < stamp and stamp < end:
				profiles[key] = {"markers":names.slice(begin, end + 1), "profile_frame":rd.get_captured_timestamps_frame()}
			if profiles.has(key) and not p.record.is_empty():
				var rec := p.record.duplicate()
				rec.merge(profiles[key])
				rec.merge({"viewport":str(rid),
					"ssao":views[id].env.ssao_enabled,"ssr":views[id].env.ssr_enabled})
				records[key] = rec
				pending.erase(id)
		if pending.is_empty():
			for id in views:
				var probe: Probe = views[id].probe
				probe.save()
				if not probe.error.is_empty():
					failure = probe.error
			return
	failure = "Missing capture or matching viewport timestamps for " + stage + ": " + str(pending) + " " + str(debug_names)

func run() -> void:
	directory = OS.get_environment("SSAO_FIXTURE_OUTPUT")
	rd = RenderingServer.get_rendering_device()
	RenderingServer.set_render_loop_enabled(false)
	if OS.get_environment("SSAO_REVERSE") == "1":
		make_view("B",-1)
		make_view("A",1)
	else:
		make_view("A",1)
		make_view("B",-1)
	for view in views.values():
		view.env.ssao_enabled = true
	for i in range(12):
		await get_tree().process_frame
		RenderingServer.force_draw(false)
	if ProjectSettings.get_setting("rendering/renderer/forward_plus/opaque_shading") == 1:
		var ready := false
		var deadline := Time.get_ticks_msec() + 45000
		while Time.get_ticks_msec() < deadline and not ready:
			await get_tree().process_frame
			RenderingServer.force_draw(false)
			var names: Array[String] = []
			for i in rd.get_captured_timestamps_count():
				names.append(rd.get_captured_timestamp_name(i))
			ready = true
			for view in views.values():
				var rid: int = view.vp.get_viewport_rid().get_id()
				var begin := names.find("vp_begin_%d" % rid)
				var end := names.find("vp_end_%d" % rid)
				if begin < 0 or end < begin or not names.slice(begin,end).has("Deferred Opaque End"):
					ready = false
			if not ready:
				OS.delay_msec(12)
		if not ready:
			failure = "Deferred opaque pipeline did not become ready for both viewports"
	await capture("warm")
	for direct in [0,1]:
		for channel in [0,1]:
			for view in views.values():
				view.env.ssao_light_affect = float(direct)
				view.env.ssao_ao_channel_affect = float(channel)
			for enabled in [false,true]:
				for view in views.values():
					view.env.ssao_enabled = enabled
				var stage := "d%d_c%d_s%d" % [direct,channel,int(enabled)]
				await capture(stage)
				await capture(stage + "_repeat")
	if OS.get_environment("SSAO_FIXTURE_REFERENCE") == "1":
		finish()
		return
	views.B.env.ssao_enabled = false
	await capture("B_off")
	views.B.vp.size = Vector2i(30,30)
	views.B.env.ssao_enabled = true
	await capture("B_tiny")
	views.B.env.ssao_enabled = false
	await capture("B_tiny_off")
	views.B.env.ssao_enabled = true
	for size in [Vector2i(31,30), Vector2i(30,31), Vector2i(123,95)]:
		views.B.vp.size = size
		var stage := "B_%dx%d" % [size.x,size.y]
		await capture(stage)
		await capture(stage + "_stable")
	views.B.env.ssr_enabled = true
	await capture("B_ssr")
	await capture("B_ssr_warm")
	views.B.env.ssr_enabled = false
	views.B.vp.size = views.A.vp.size
	await capture("B_restored")
	await capture("B_restored_stable")
	finish()

func finish() -> void:
	var file := FileAccess.open(directory.path_join("manifest.json"), FileAccess.WRITE)
	file.store_string(JSON.stringify({"records":records,"failure":failure,"driver":RenderingServer.get_current_rendering_driver_name(),
		"adapter":rd.get_device_name(),"api":RenderingServer.get_video_adapter_api_version(),
		"opaque_shading":ProjectSettings.get_setting("rendering/renderer/forward_plus/opaque_shading")}, "\t"))
	for view in views.values():
		view.probe.release()
	get_tree().quit(1 if not failure.is_empty() else 0)

func _ready() -> void:
	run.call_deferred()
