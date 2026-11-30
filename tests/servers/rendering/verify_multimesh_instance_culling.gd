extends SceneTree
## Compare compacted source IDs to independently placed MeshInstance3Ds.
var scene_name := OS.get_environment("MM_CASE")
var route := OS.get_environment("MM_ROUTE")
var output := OS.get_environment("MM_OUTPUT")
var group := MultiMeshInstance3D.new()
var data := MultiMesh.new()
var camera := Camera3D.new()
var xf_list: Array[Transform3D] = []
var expected: Array[bool] = []
var holder := Node3D.new()
var objects: Array[MeshInstance3D] = []
var second_view: SubViewport

func _initialize() -> void:
	run.call_deferred()

func quad(indexed: bool, dense: bool) -> ArrayMesh:
	var result := ArrayMesh.new()
	var a := []
	a.resize(Mesh.ARRAY_MAX)
	var verts := PackedVector3Array()
	var indices := PackedInt32Array()
	var n := 12 if dense else 1
	for y in n + 1:
		for x in n + 1:
			verts.append(Vector3(float(x) / n - 0.5, float(y) / n - 0.5, 0.0))
	for y in n:
		for x in n:
			var k := y * (n + 1) + x
			indices.append_array(PackedInt32Array([k,k+n+1,k+1,k+1,k+n+1,k+n+2]))
	if indexed:
		a[Mesh.ARRAY_VERTEX] = verts
		a[Mesh.ARRAY_INDEX] = indices
	else:
		var expanded := PackedVector3Array()
		for i in indices:
			expanded.append(verts[i])
		a[Mesh.ARRAY_VERTEX] = expanded
	if scene_name == "group-lod":
		var coarse := PackedInt32Array([0,2,1])
		if route == "reference":
			a[Mesh.ARRAY_INDEX] = coarse
		result.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, a, [], {0.000001: coarse} if route != "reference" else {})
	else:
		result.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, a)
	var shader := Shader.new()
	shader.code = """shader_type spatial;
render_mode unshaded, cull_disabled;
instance uniform vec4 ref_values;
uniform bool reference;
varying flat vec3 tag;
void vertex() {
	int id = reference ? int(ref_values.x) : INSTANCE_ID;
	tag = vec3(float(1 + id % 11) / 12.0, reference ? ref_values.y : COLOR.r,
			reference ? ref_values.z : INSTANCE_CUSTOM.r);
}
void fragment() { ALBEDO = tag; }"""
	var mat := ShaderMaterial.new()
	mat.shader = shader
	mat.set_shader_parameter("reference", route == "reference")
	result.surface_set_material(0, mat)
	return result

func add_xf(pos: Vector3, scale: Vector3, keep := true) -> void:
	xf_list.append(Transform3D(Basis().scaled(scale), pos))
	expected.append(keep)

func configure() -> void:
	if scene_name.begins_with("bench"):
		var layout := scene_name.trim_prefix("bench-")
		if layout == "occluded":
			add_xf(Vector3(0,0,-3), Vector3(5,4,1))
		for i in 2048:
			var x := float(i % 64 - 32) * 0.10
			var y := float(i / 64 - 16) * 0.10
			if layout == "frustum" and i % 8 != 0:
				x += 60.0
			add_xf(Vector3(x,y,-8), Vector3(0.08,0.08,1))
		return
	match scene_name:
		"frustum", "nonindexed", "ortho":
			for i in 135:
				var x := float(i % 15 - 7) * 0.48
				var y := float(i / 15 - 4) * 0.44
				if i % 3 == 1:
					x += 60
				add_xf(Vector3(x,y,-8), Vector3(0.34,0.33,1), i % 3 != 1)
			if scene_name == "ortho":
				camera.set_orthogonal(6.0, 0.1, 120)
			# The owner aggregate overlaps the frustum throughout.
			holder.transform = Transform3D(Basis(Vector3.BACK,0.08).scaled(Vector3(1.04,0.97,1)), Vector3(0.11,0.03,0))
		"distance":
			add_xf(Vector3(-2,0,-5), Vector3.ONE)
			add_xf(Vector3(0,0,-10), Vector3.ONE) # Exact inclusive limit.
			add_xf(Vector3(2,0,-12), Vector3.ONE, false)
			add_xf(Vector3(2.5,1,-9.8), Vector3(3,0.6,1)) # Near edge inside, center outside.
		"empty":
			add_xf(Vector3(-2,0,-15), Vector3.ONE, false)
			add_xf(Vector3(2,0,-18), Vector3.ONE, false)
		"group-lod":
			if route != "full":
				root.mesh_lod_threshold = 4.0
			for i in 12:
				var x := 55.0 if i % 3 == 1 else float(i - 5) * 1.8
				add_xf(Vector3(x,0,-24), Vector3(1.05,1.05,1), i % 3 != 1)
		"ignore-all":
			RenderingServer.instance_set_ignore_culling(group.get_instance(), true)
			add_xf(Vector3(-2,0,-5), Vector3.ONE)
			add_xf(Vector3(2,0,-15), Vector3.ONE)
		"hzb", "hzb-no-prepass", "hzb-ignore", "hzb-motion", "hzb-views", "hzb-mixed":
			add_xf(Vector3(0,0,-3), Vector3(3.1,2.8,1))
			add_xf(Vector3(0,0,-8), Vector3(0.5,0.5,1))
			add_xf(Vector3(4.1,0,-6), Vector3(0.8,0.8,1))
			add_xf(Vector3(2.9,0.7,-6), Vector3(1.3,0.7,1)) # Straddles occluder edge.
			if scene_name == "hzb-ignore":
				group.ignore_occlusion_culling = true
		"prefix":
			for i in 80:
				var x := 35.0 if i % 2 else float(i % 16 - 8) * 0.42
				add_xf(Vector3(x,float(i / 16 - 2)*0.53,-8), Vector3(0.35,0.35,1), i < 67 and i % 2 == 0)
		_:
			push_error("Unknown fixture " + scene_name)

func run() -> void:
	root.mesh_lod_threshold = 0
	var env := WorldEnvironment.new()
	env.environment = Environment.new()
	env.environment.background_mode = Environment.BG_COLOR
	env.environment.background_color = Color.BLACK
	root.add_child(env)
	root.add_child(camera)
	camera.set_perspective(60,0.1,120)
	root.add_child(holder)
	configure()
	var mesh := quad(scene_name != "nonindexed", scene_name.begins_with("bench"))
	data.transform_format = MultiMesh.TRANSFORM_3D
	data.use_colors = true
	data.use_custom_data = true
	data.mesh = mesh
	data.instance_count = xf_list.size()
	for i in xf_list.size():
		var color_value := float(1 + i % 3) * 0.25
		var custom_value := float(1 + i % 7) * 0.125
		if route == "reference":
			if expected[i]:
				var obj := MeshInstance3D.new()
				obj.mesh = mesh
				obj.transform = xf_list[i]
				obj.set_instance_shader_parameter("ref_values",Vector4(i,color_value,custom_value,0))
				holder.add_child(obj)
				objects.append(obj)
		else:
			data.set_instance_transform(i,xf_list[i])
			data.set_instance_color(i,Color(color_value,0,0))
			data.set_instance_custom_data(i,Color(custom_value,0,0))
	if route == "reference":
		group.free()
	else:
		group.multimesh = data
		if scene_name == "prefix":
			data.visible_instance_count = 67
		holder.add_child(group)
	if scene_name == "hzb-views":
		second_view = SubViewport.new()
		second_view.size = Vector2i(480, 270)
		second_view.render_target_update_mode = SubViewport.UPDATE_ALWAYS
		root.add_child(second_view)
		second_view.world_3d = root.world_3d
		var second_camera := Camera3D.new()
		second_view.add_child(second_camera)
		second_camera.set_perspective(60,0.1,120)
		second_camera.position = Vector3(7,0,0)
		second_camera.look_at(Vector3(0,0,-7),Vector3.UP)
	if scene_name == "hzb-mixed":
		var box := BoxMesh.new()
		box.size = Vector3(0.15,0.2,0.1)
		var m := StandardMaterial3D.new()
		m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		box.material = m
		for i in 16:
			var prop := MeshInstance3D.new()
			prop.mesh = box
			prop.position = Vector3(-4.0 + 0.54*i, -2.0, -6)
			root.add_child(prop)
	var viewport := root.get_viewport_rid()
	print("MM_SETTINGS ", ProjectSettings.get_setting("rendering/renderer/forward_plus/multimesh_gpu_culling"), " ",
			ProjectSettings.get_setting("rendering/renderer/forward_plus/multimesh_gpu_lod"), " ",
			ProjectSettings.get_setting("rendering/renderer/forward_plus/gpu_scene_hzb"), " ",
			ProjectSettings.get_setting("rendering/renderer/forward_plus/multimesh_instance_cull_distance"))
	if scene_name.begins_with("bench") and OS.get_environment("MM_AUDIT") != "1":
		RenderingServer.viewport_set_measure_render_time(viewport, true)
		for i in 50:
			await process_frame
		var samples := []
		var last := Time.get_ticks_usec()
		for i in 72:
			await process_frame
			var now := Time.get_ticks_usec()
			samples.append([RenderingServer.get_frame_setup_time_cpu() + RenderingServer.viewport_get_measured_render_time_cpu(viewport),
					RenderingServer.viewport_get_measured_render_time_gpu(viewport), (now-last)/1000.0])
			last = now
		var f := FileAccess.open(output+".json",FileAccess.WRITE)
		f.store_string(JSON.stringify(samples))
		f.close()
	else:
		for i in 14:
			await process_frame
		await RenderingServer.frame_post_draw
		if root.get_texture().get_image().save_png(output+".png") != OK:
			quit(2)
			return
		if scene_name == "hzb-views":
			if second_view.get_texture().get_image().save_png(output+".second.png") != OK:
				quit(2)
				return
		if scene_name == "hzb-motion":
			for stage in ["open", "closed"]:
				await process_frame
				var owner_xf := xf_list[0]
				if stage == "open":
					owner_xf.origin.x -= 2.1
				if route == "reference":
					objects[0].transform = owner_xf
				else:
					data.set_instance_transform(0, owner_xf)
				await RenderingServer.frame_post_draw
				if root.get_texture().get_image().save_png(output+"."+stage+".png") != OK:
					quit(2)
					return
				for i in 8:
					await process_frame
		for i in 6:
			await process_frame
	print("MM_DONE ", RenderingServer.get_current_rendering_driver_name(), " ", RenderingServer.get_video_adapter_name())
	quit()
