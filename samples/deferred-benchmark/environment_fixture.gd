extends RefCounted

var environment: Environment
var polished: StandardMaterial3D

func configure(benchmark, world_environment: Environment) -> void:
	environment = world_environment
	var sky_shader := Shader.new()
	sky_shader.code = """
shader_type sky;
void sky() {
	vec3 d = EYEDIR;
	float band = smoothstep(-0.23, 0.47, dot(d, normalize(vec3(0.9, 0.38, -0.52))));
	float sun = pow(max(dot(d, normalize(vec3(-0.17, 0.48, 0.86))), 0.0), 17.0);
	COLOR = mix(vec3(0.033, 0.18, 0.5), vec3(0.89, 0.37, 0.045), band) + vec3(1.4, 0.92, 0.25) * sun;
}
"""
	var sky_material := ShaderMaterial.new()
	sky_material.shader = sky_shader
	var sky := Sky.new()
	sky.process_mode = Sky.PROCESS_MODE_QUALITY
	sky.radiance_size = Sky.RADIANCE_SIZE_128
	sky.sky_material = sky_material
	environment.sky = sky
	environment.background_mode = Environment.BG_SKY
	environment.reflected_light_source = Environment.REFLECTION_SOURCE_SKY
	environment.sky_rotation = Vector3(0.18, 0.32, -0.21)
	environment.fog_enabled = true
	environment.fog_density = 0.081
	environment.fog_light_color = Color(0.71, 0.37, 0.29)
	environment.fog_aerial_perspective = 0.39
	environment.fog_sky_affect = 0.22
	environment.fog_sun_scatter = 0.65

	var sphere := SphereMesh.new()
	sphere.radius = 0.59
	sphere.height = 1.18
	polished = benchmark.make_material(Color(0.91, 0.88, 0.84), 0.13, 0.88)
	benchmark.add_mesh(sphere, Vector3(0.11, 0.08, 0.71), polished)
	benchmark.add_mesh(sphere, Vector3(1.64, -0.46, 1.12), benchmark.make_material(Color(0.77, 0.91, 0.82), 0.8, 0.82))
	if benchmark.options.environment_sun:
		var sun := DirectionalLight3D.new()
		sun.rotation_degrees = Vector3(-22.0, 163.0, 0.0)
		sun.light_energy = 0.48
		benchmark.viewport.add_child(sun)

func regions(benchmark) -> Dictionary:
	var camera: Camera3D = benchmark.viewport.get_camera_3d()
	var size: Vector2i = benchmark.viewport.size
	var side := maxi(3, size.y / 20)
	var result := {"sky": [size.x / 5, 1, side, side]}
	var points := {"polished": Vector3(0.11, 0.08, 0.71), "rough": Vector3(1.64, -0.46, 1.12)}
	if benchmark.options.get("with_glass", false):
		points["glass"] = Vector3(1.29, 0.43, 0.74)
	for key in points:
		var center := Vector2i(camera.unproject_position(points[key]))
		result[key] = [center.x - side / 2, center.y - side / 2, side, side]
	return result

func capture_controls(benchmark, reference: Image, path: String) -> Dictionary:
	var result := {}
	var cases := [
		[environment, "reflected_light_source", Environment.REFLECTION_SOURCE_DISABLED, "sky-reflection"],
		[environment, "ambient_light_source", Environment.AMBIENT_SOURCE_SKY, "sky-ambient"],
		[environment, "sky_rotation", Vector3(0.12, 2.08, 0.44), "sky-rotation"],
		[polished, "roughness", 0.82, "polished-roughness"],
		[environment, "fog_enabled", false, "fog"],
		[environment, "fog_aerial_perspective", 0.0, "fog-aerial"],
		[environment, "fog_sky_affect", 1.0, "fog-sky"],
		[environment, "fog_mode", Environment.FOG_MODE_DEPTH, "depth-fog"],
	]
	environment.fog_depth_begin = 0.5
	environment.fog_depth_end = 12.0
	for entry in cases:
		var target: Object = entry[0]
		var property: StringName = entry[1]
		var original: Variant = target.get(property)
		target.set(property, entry[2])
		var control: Dictionary = await benchmark.measure_feature(reference, path, entry[3], 3000)
		target.set(property, original)
		if control.has("failure"):
			return control
		result[entry[3] + "_control"] = control
	return result
