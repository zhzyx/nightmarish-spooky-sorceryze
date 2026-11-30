extends Node3D
## A real Terrain3D CPU height source with GPU-selected, indirect MultiMesh tiles.
## Call setup after the viewport and camera enter the tree. The caller owns the lights.
## Hide only the terrain or disable only its shadow casting for matched captures.

var terrain: Terrain3D
var _cvars: Object
var _previous_mode: Variant
var _owns_mode := false

func setup(viewport: SubViewport, camera: Camera3D, render_layers: int = 1) -> Error:
	if terrain != null or viewport == null or camera == null or not viewport.is_inside_tree() or camera.get_viewport() != viewport:
		return ERR_INVALID_PARAMETER
	if RenderingServer.get_rendering_device() == null or not Engine.has_singleton("CVars"):
		return ERR_UNAVAILABLE
	if get_parent() == null:
		viewport.add_child(self)
	if get_viewport() != viewport:
		return ERR_INVALID_PARAMETER

	terrain = Terrain3D.new()
	terrain.free_editor_textures = false
	terrain.render_layers = render_layers
	terrain.cast_shadows = RenderingServer.SHADOW_CASTING_SETTING_ON
	_cvars = Engine.get_singleton("CVars")
	_previous_mode = _cvars.get_value("r.Terrain3D.Mode")
	_cvars.set_value("r.Terrain3D.Mode", 1)
	_owns_mode = true
	add_child(terrain)
	terrain.region_size = Terrain3D.SIZE_64
	terrain.material.world_background = Terrain3DMaterial.NONE
	terrain.set_camera(camera)
	terrain.set_clipmap_target(camera)

	# Use the built-in material shader and texture-array path. Generated textures
	# avoid external imports and have a recognizable color and roughness.
	var albedo := Image.create_empty(32, 32, false, Image.FORMAT_RGBA8)
	var normal := Image.create_empty(32, 32, false, Image.FORMAT_RGBA8)
	for z in 32:
		for x in 32:
			var grain := 0.5 + 0.5 * cos(TAU * x / 16.0) * sin(TAU * z / 16.0)
			albedo.set_pixel(x, z, Color(0.36 + 0.08 * grain, 0.48 + 0.07 * grain, 0.24, 0.5))
	normal.fill(Color(0.5, 0.5, 1.0, 0.72))
	albedo.generate_mipmaps()
	normal.generate_mipmaps()
	var asset := Terrain3DTextureAsset.new()
	asset.albedo_texture = ImageTexture.create_from_image(albedo)
	asset.normal_texture = ImageTexture.create_from_image(normal)
	asset.uv_scale = 0.5
	terrain.assets.set_texture_asset(0, asset)

	# Covers the combined benchmark camera target at (2, 0.05, 2). The small
	# ridge on the sunward side can cast onto the lower receiving surface.
	for rz in range(-1, 1):
		for rx in range(-1, 1):
			var region := terrain.data.add_region_blank(Vector2i(rx, rz), false)
			if region == null:
				release()
				return ERR_CANT_CREATE
			var heights := Image.create_empty(64, 64, false, Image.FORMAT_RF)
			for z in 64:
				for x in 64:
					var dx := (rx * 64 + x - 0.0) / 0.95
					var dz := (rz * 64 + z - 3.0) / 2.2
					var height := -0.20 + 2.65 * exp(-dx * dx - dz * dz)
					heights.set_pixel(x, z, Color(height, 0, 0))
			region.set_height_map(heights)
			region.calc_height_range()
	terrain.data.update_maps()
	return OK

func set_terrain_visible(enabled: bool) -> void:
	if is_instance_valid(terrain):
		terrain.visible = enabled

func set_cast_shadows(enabled: bool) -> void:
	if is_instance_valid(terrain):
		terrain.cast_shadows = RenderingServer.SHADOW_CASTING_SETTING_ON if enabled else RenderingServer.SHADOW_CASTING_SETTING_OFF

func release() -> void:
	if is_instance_valid(terrain):
		terrain.free()
	terrain = null
	_restore_mode()

func _exit_tree() -> void:
	_restore_mode()

func _restore_mode() -> void:
	if _owns_mode:
		_cvars.set_value("r.Terrain3D.Mode", _previous_mode)
		_owns_mode = false
