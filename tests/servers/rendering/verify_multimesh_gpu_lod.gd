extends SceneTree
## Direct comparison of the actual indexed LOD silhouettes and per-instance vertex data.
var objects: Array[MeshInstance3D] = []
var group := MultiMeshInstance3D.new()
var data := MultiMesh.new()
var cam := Camera3D.new()
var holder := Node3D.new()
var reference := OS.get_environment("LOD_ROUTE") == "reference"
var output := OS.get_environment("LOD_OUTPUT")
var transforms: Array[Transform3D] = []
var snapshots := {}
var total := 135

func _initialize() -> void:
	run.call_deferred()

func make_mesh() -> ArrayMesh:
	var result := ArrayMesh.new()
	for surface in 2:
		var a := []
		a.resize(Mesh.ARRAY_MAX)
		var shift := Vector3(0.27 if surface else -0.27, 0, 0)
		var points := PackedVector3Array([Vector3(-0.24,-0.46,0),Vector3(-0.24,0.46,0),Vector3(0.24,0.46,0),Vector3(0.24,-0.46,0),Vector3(0,0,0)])
		for i in points.size():
			points[i] += shift
		a[Mesh.ARRAY_VERTEX] = points
		a[Mesh.ARRAY_INDEX] = PackedInt32Array([0,1,4,1,2,4,2,3,4,3,0,4])
		var thresholds := [0.19, 0.54] if surface == 0 else [0.22, 0.62]
		result.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES,a,[],{
			thresholds[0]:PackedInt32Array([0,1,4,1,2,4]),
			thresholds[1]:PackedInt32Array([2,3,4])})
		var shader := Shader.new()
		shader.code = """shader_type spatial;
render_mode unshaded, cull_disabled;
instance uniform vec4 ref_values;
uniform bool use_ref;
varying flat vec3 tag;
void vertex(){
	int id = use_ref ? int(ref_values.x) : INSTANCE_ID;
	float c = use_ref ? ref_values.y : COLOR.r;
	float d = use_ref ? ref_values.z : INSTANCE_CUSTOM.r;
	tag = vec3(float(1 + id % 5) / 5.0, c, d);
}
void fragment(){ ALBEDO=tag; }"""
		var mat := ShaderMaterial.new()
		mat.shader = shader
		mat.set_shader_parameter("use_ref",reference)
		result.surface_set_material(surface,mat)
	return result

func capture(label: String) -> void:
	await RenderingServer.frame_post_draw
	var image := root.get_texture().get_image()
	if image.save_png(output+"."+label+".png") != OK:
		quit(3)
	snapshots[label] = image.get_size()

func grid_indices(step: int) -> PackedInt32Array:
	var idx := PackedInt32Array()
	for y in range(0, 16, step):
		for x in range(0, 16, step):
			var corner := 17 * y + x
			idx.append_array(PackedInt32Array([corner, corner + step * 17, corner + step, corner + step,
					corner + step * 17, corner + step * 18]))
	return idx

func benchmark(layout: String) -> void:
	# All three LODs represent the same square, with 512, 32 and 2 triangles.
	var a := []
	a.resize(Mesh.ARRAY_MAX)
	var verts := PackedVector3Array()
	for y in 17:
		for x in 17:
			verts.append(Vector3(float(x) / 16 - 0.5, float(y) / 16 - 0.5, 0))
	a[Mesh.ARRAY_VERTEX] = verts
	a[Mesh.ARRAY_INDEX] = grid_indices(1)
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, a, [], {0.28:grid_indices(4), 0.9:grid_indices(16)})
	var material := StandardMaterial3D.new()
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.cull_mode = BaseMaterial3D.CULL_DISABLED
	mesh.surface_set_material(0, material)
	data.transform_format = MultiMesh.TRANSFORM_3D
	data.mesh = mesh
	data.instance_count = 4096
	for i in data.instance_count:
		var z := 3.0 if layout == "near" else float([3, 14, 55, 62][i % 4])
		var pos := Vector3((i % 64 - 31.5) * z * 0.023, (i / 64 - 31.5) * z * 0.015,-z)
		data.set_instance_transform(i, Transform3D(Basis().scaled(Vector3.ONE * 0.3), pos))
	group.multimesh = data
	group.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	root.add_child(group)
	if OS.get_environment("LOD_AUDIT") == "1":
		for i in 18:
			await process_frame
		print("MULTIMESH_LOD_TEST ", RenderingServer.get_current_rendering_driver_name(), " ", layout)
		quit()
		return
	var rid := root.get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(rid, true)
	for i in 80:
		await process_frame
	var samples := []
	var last := Time.get_ticks_usec()
	for i in 160:
		await process_frame
		var now := Time.get_ticks_usec()
		samples.append([RenderingServer.get_frame_setup_time_cpu() + RenderingServer.viewport_get_measured_render_time_cpu(rid),
				RenderingServer.viewport_get_measured_render_time_gpu(rid), (now - last) / 1000.0])
		last = now
	var result := FileAccess.open(output + ".json", FileAccess.WRITE)
	result.store_string(JSON.stringify(samples))
	result.close()
	print("MULTIMESH_LOD_TEST ", RenderingServer.get_current_rendering_driver_name(), " ", layout)
	quit()

func run() -> void:
	root.mesh_lod_threshold = 4.0
	var env := WorldEnvironment.new()
	env.environment = Environment.new()
	env.environment.background_mode = Environment.BG_COLOR
	env.environment.background_color = Color.BLACK
	root.add_child(env)
	root.add_child(cam)
	cam.set_perspective(60,0.1,180)
	root.add_child(holder)
	var layout := OS.get_environment("LOD_BENCHMARK")
	if !layout.is_empty():
		await benchmark(layout)
		return
	if OS.get_environment("LOD_COEXISTENCE") == "1":
		var box := BoxMesh.new()
		box.size = Vector3(0.16, 0.11, 0.08)
		var shader := Shader.new()
		shader.code = "shader_type spatial; render_mode unshaded; void fragment(){ ALBEDO = vec3(0.5, 0.8, 1.0); }"
		var mat := ShaderMaterial.new()
		mat.shader = shader
		box.material = mat
		for i in 16:
			var node := MeshInstance3D.new()
			node.mesh = box
			node.position = Vector3(-3.5 + 0.45 * i, 1.7, -7.0 - float(i % 4))
			root.add_child(node)
	var mesh := make_mesh()
	data.transform_format = MultiMesh.TRANSFORM_3D
	data.use_colors = true
	data.use_custom_data = true
	data.mesh = mesh
	data.instance_count = total
	if reference:
		group.free()
	else:
		group.multimesh = data
		holder.add_child(group)
	for i in total:
		var depth: float = [3.0,12.0,39.0][i % 3]
		var pos := Vector3((i % 15 - 7) * depth * 0.09,(i / 15 - 4) * depth * 0.116,-depth)
		var basis := Basis(Vector3.BACK, float(i % 5) * 0.1).scaled(Vector3(0.32,0.23,0.35))
		var xf := Transform3D(basis,pos)
		var col := float(1 + i % 3) * 0.25
		var custom := float(1 + i % 7) * 0.125
		transforms.append(xf)
		if reference:
			var node := MeshInstance3D.new()
			node.mesh = mesh
			holder.add_child(node)
			node.transform = xf
			node.set_instance_shader_parameter("ref_values",Vector4(i,col,custom,0))
			objects.append(node)
		else:
			data.set_instance_transform(i,xf)
			data.set_instance_color(i,Color(col,0,0))
			data.set_instance_custom_data(i,Color(custom,0,0))
	for i in 10:
		await process_frame
	await capture("initial")
	holder.transform = Transform3D(Basis(Vector3.UP,0.14).scaled(Vector3(1.125,0.875,1.0)),Vector3(0.25,0,-0.5))
	cam.position = Vector3(0.4,0.2,2.5)
	await capture("moved")
	if reference:
		for i in range(67,total):
			objects[i].visible = false
	else:
		data.visible_instance_count = 67
	await capture("prefix")
	var moved := transforms[17]
	moved.origin = Vector3(-1.3,0.1,-3)
	if reference:
		objects[17].transform = moved
	else:
		data.set_instance_transform(17,moved)
	await capture("edited")
	cam.set_orthogonal(8.0,0.1,180)
	await capture("ortho")
	root.mesh_lod_threshold = 0.0
	await capture("disabled")
	# The receiver is behind the instances. A tilted sun moves their shadows
	# outside the silhouettes so the image actually witnesses shadow LOD.
	root.mesh_lod_threshold = 4.0
	cam.set_perspective(60, 0.1, 180)
	var receiver := MeshInstance3D.new()
	var plane := QuadMesh.new()
	plane.size = Vector2(160,100)
	var material := StandardMaterial3D.new()
	material.albedo_color = Color.WHITE
	plane.material = material
	receiver.mesh = plane
	receiver.position.z = -53
	receiver.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	root.add_child(receiver)
	var sun := DirectionalLight3D.new()
	sun.rotation.y = 0.23
	sun.directional_shadow_mode = DirectionalLight3D.SHADOW_ORTHOGONAL
	sun.directional_shadow_max_distance = 100
	root.add_child(sun)
	for i in 5:
		await process_frame
	await capture("shadow_off")
	sun.shadow_enabled = true
	for i in 5:
		await process_frame
	await capture("shadow_on")
	for i in 8:
		await process_frame
	print("MULTIMESH_LOD_TEST ", RenderingServer.get_current_rendering_driver_name(), " ", snapshots.keys())
	quit()
