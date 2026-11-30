extends SceneTree

var nodes: Array[MultiMeshInstance3D] = []
var output := OS.get_environment("MM_BATCH_OUTPUT")
var scenario := OS.get_environment("MM_BATCH_CASE")

func _initialize() -> void:
	run.call_deferred()

func make_mesh() -> ArrayMesh:
	var mesh := ArrayMesh.new()
	var a := []
	a.resize(Mesh.ARRAY_MAX)
	a[Mesh.ARRAY_VERTEX] = PackedVector3Array([Vector3(-0.3, -0.4, 0), Vector3(-0.3, 0.4, 0),
			Vector3(0.3, 0.4, 0), Vector3(0.3, -0.4, 0)])
	if scenario != "nonindexed":
		a[Mesh.ARRAY_INDEX] = PackedInt32Array([0, 1, 2, 2, 3, 0])
	else:
		a[Mesh.ARRAY_VERTEX] = PackedVector3Array([a[Mesh.ARRAY_VERTEX][0], a[Mesh.ARRAY_VERTEX][1], a[Mesh.ARRAY_VERTEX][2]])
	var lods := {0.13: PackedInt32Array([0, 1, 2]), 0.30: PackedInt32Array([2, 3, 0])} if scenario in ["lod", "lod-only", "overlap", "ranges", "bench-lod"] else {}
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, a, [], lods)
	var shader := Shader.new()
	shader.code = """shader_type spatial;
render_mode unshaded, cull_disabled;
uniform float tint_weight = 0.5;
instance uniform float owner_tint;
varying flat vec3 tag;
void vertex() {
	tag = vec3(float(1 + INSTANCE_ID % 5) / 6.0, COLOR.r, INSTANCE_CUSTOM.g);
}
void fragment() { ALBEDO = vec3(tag.r, tag.g * tint_weight + owner_tint * 0.5, tag.b); }"""
	if scenario == "transparent":
		shader.code = shader.code.replace("ALBEDO =", "ALPHA = 0.5; ALBEDO =")
	var mat := ShaderMaterial.new()
	mat.shader = shader
	mesh.surface_set_material(0, mat)
	if scenario == "multi":
		var second: PackedVector3Array = a[Mesh.ARRAY_VERTEX].duplicate()
		for i in second.size():
			second[i].y += 0.8
		a[Mesh.ARRAY_VERTEX] = second
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, a)
		var other: ShaderMaterial = mat.duplicate()
		other.set_shader_parameter("tint_weight", 0.25)
		mesh.surface_set_material(1, other)
	return mesh

func add_group(mesh: Mesh, group_id: int, count: int) -> MultiMeshInstance3D:
	var group := MultiMeshInstance3D.new()
	var data := MultiMesh.new()
	data.transform_format = MultiMesh.TRANSFORM_3D
	data.use_colors = true
	data.use_custom_data = true
	data.mesh = mesh
	data.instance_count = count
	for i in count:
		var z: float = [-6.0, -12.0, -32.0, 3.0][i % 4]
		if scenario == "ranges":
			z = [-6.0, -12.0, -32.0][group_id / 2]
		var pos := Vector3((i % 2) * 0.1, (i / 4 - 1.0) * 1.15 + float(group_id % 2) * 0.18, z)
		if scenario == "zero" and group_id == 2:
			pos.y = 100.0 if i % 2 else -100.0
		var basis := Basis()
		if scenario == "bench-lod":
			pos.x = ((i % 4) - 1.5) * 0.07
			pos.y = ((i / 4) - 3.5) * 0.05
			basis = basis.scaled(Vector3.ONE * 0.4)
		data.set_instance_transform(i, Transform3D(basis, pos))
		data.set_instance_color(i, Color(float(1 + (i + group_id) % 4) / 5.0, 0, 0))
		data.set_instance_custom_data(i, Color(0, float(1 + (i + group_id * 2) % 7) / 8.0, 0))
	group.multimesh = data
	group.position.x = (group_id - 2.5) * 1.0
	if scenario == "overlap":
		group.position.x *= 0.05
	root.add_child(group)
	group.set_instance_shader_parameter("owner_tint", float(1 + group_id % 5) / 6.0)
	return group

func capture(label: String) -> void:
	for i in 4:
		await process_frame
	await RenderingServer.frame_post_draw
	var image := root.get_texture().get_image()
	if image.save_png(output + "-" + label + ".png") != OK:
		quit(3)
	print("BATCH_FRAME ", label, " calls=", root.get_render_info(Viewport.RENDER_INFO_TYPE_VISIBLE, Viewport.RENDER_INFO_DRAW_CALLS_IN_FRAME))

func run() -> void:
	var camera := Camera3D.new()
	root.add_child(camera)
	camera.set_perspective(60.0, 0.1, 120.0)
	root.mesh_lod_threshold = 4.0
	var mesh := make_mesh()
	if scenario in ["bench", "bench-lod"]:
		if scenario == "bench":
			for i in 1024:
				var group := add_group(mesh, i, 8)
				group.position = Vector3((i % 32 - 15.5) * 0.43, (i / 32 - 15.5) * 0.18, -5)
		else:
			for i in 64:
				var group := add_group(mesh, i, 32)
				group.position = Vector3((i % 8 - 3.5) * 0.7, (i / 8 - 3.5) * 0.78, 0)
		var viewport := root.get_viewport_rid()
		RenderingServer.viewport_set_measure_render_time(viewport, true)
		for i in 60:
			await process_frame
		var samples := []
		for i in 120:
			await process_frame
			samples.append([RenderingServer.get_frame_setup_time_cpu() + RenderingServer.viewport_get_measured_render_time_cpu(viewport),
					RenderingServer.viewport_get_measured_render_time_gpu(viewport)])
		print("BATCH_BENCH_CALLS ", root.get_render_info(Viewport.RENDER_INFO_TYPE_VISIBLE, Viewport.RENDER_INFO_DRAW_CALLS_IN_FRAME))
		print("BATCH_BENCH ", JSON.stringify(samples))
	else:
		for i in 6:
			var group := add_group(mesh, i, 12)
			nodes.append(group)
			if scenario == "mixed":
				# Different material, opposite winding and transform layout must split runs.
				if i == 1:
					group.material_override = mesh.surface_get_material(0).duplicate()
					group.material_override.set_shader_parameter("tint_weight", 0.1)
				if i == 3:
					group.scale.x = -1.0
				if i == 4:
					var alternative := MultiMesh.new()
					alternative.transform_format = MultiMesh.TRANSFORM_3D
					alternative.mesh = mesh
					alternative.instance_count = 1
					alternative.set_instance_transform(0, Transform3D(Basis(), Vector3(0, 0, -8)))
					group.multimesh = alternative
		if scenario == "multi":
			var prop_mesh := BoxMesh.new()
			prop_mesh.size = Vector3(0.2, 0.3, 0.2)
			for i in 16:
				var prop := MeshInstance3D.new()
				prop.mesh = prop_mesh
				prop.position = Vector3((i - 7.5) * 0.3, -1.8, -5)
				root.add_child(prop)
		if scenario == "hzb":
			var wall := MeshInstance3D.new()
			var box := BoxMesh.new()
			box.size = Vector3(1.8, 3.2, 0.3)
			wall.mesh = box
			wall.position = Vector3(0, 0, -4)
			root.add_child(wall)
		if scenario == "shadow":
			var sun := DirectionalLight3D.new()
			sun.rotation.y = 0.3
			sun.directional_shadow_mode = DirectionalLight3D.SHADOW_ORTHOGONAL
			sun.shadow_enabled = true
			root.add_child(sun)
			var receiver := MeshInstance3D.new()
			var quad := QuadMesh.new()
			quad.size = Vector2(90, 90)
			receiver.mesh = quad
			receiver.position.z = -35
			receiver.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			root.add_child(receiver)
		for i in 10:
			await process_frame
		await capture("initial")
		if scenario == "external":
			# Acquiring the public RID after warming the static cache makes future RD writes observable.
			var buffer := RenderingServer.multimesh_get_buffer_rd_rid(nodes[0].multimesh.get_rid())
			var raw := PackedFloat32Array([0.0, 1.0, 0.0, 1.0]).to_byte_array()
			RenderingServer.call_on_render_thread(func(): RenderingServer.get_rendering_device().buffer_update(buffer, 64, 16, raw))
			await capture("rdedit")
		nodes[0].position.y += 0.8
		nodes[0].multimesh.visible_instance_count = 5
		nodes[2].set_instance_shader_parameter("owner_tint", 0.0)
		nodes[2].multimesh.set_instance_transform(3, Transform3D(Basis(), Vector3(0, 1.7, -6)))
		nodes[2].multimesh.set_instance_custom_data(3, Color(0, 1, 0))
		nodes[5].multimesh.visible_instance_count = 0
		await capture("edited")
		nodes[1].free()
		nodes[1] = add_group(mesh, 1, 7)
		nodes[5].multimesh = nodes[0].multimesh
		nodes[5].position.y += 1.3
		await capture("recreated")
		if scenario == "zero":
			for node in nodes:
				for i in node.multimesh.instance_count:
					var xf := node.multimesh.get_instance_transform(i)
					xf.origin.y = 100.0 if i % 2 else -100.0
					node.multimesh.set_instance_transform(i, xf)
			await capture("empty")
	print("BATCH_DONE ", RenderingServer.get_current_rendering_driver_name())
	quit()
