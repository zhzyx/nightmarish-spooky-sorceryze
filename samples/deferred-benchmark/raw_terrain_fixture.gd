extends Node3D
## Indexed GPU terrain registered directly with RenderingServer. The combined
## benchmark provides the camera and lights, and owns shadow atlas scheduling.

const CELLS := 96
const SPACING := 12.0 / CELLS
const ROW := CELLS + 1
const VERTEX_STRIDE := 48
const INDEX_COUNT := CELLS * CELLS * 6
const INDIRECT_COMMAND_BYTES := 5 * 4
const MATERIAL_CODE := """
shader_type spatial;
render_mode depth_draw_opaque, cull_back, diffuse_burley, specular_schlick_ggx;
void fragment() {
	ALBEDO = COLOR.rgb;
	ROUGHNESS = 0.76;
	SPECULAR = 0.28;
}
"""

var _terrain := RID()
var _material: ShaderMaterial
var _layers := 1
var _vertex_format := -1
var _vertex_array := RID()
var _index_array := RID()
var _color_args := RID()
var _shadow_args := RID()
var _owned_rd: Array[RID] = []

func setup(viewport: SubViewport, camera: Camera3D, render_layers: int = 1) -> Error:
	if _terrain.is_valid() or viewport == null or camera == null or not viewport.is_inside_tree() or camera.get_viewport() != viewport:
		return ERR_INVALID_PARAMETER
	if RenderingServer.get_rendering_device() == null:
		return ERR_UNAVAILABLE
	if get_parent() == null:
		viewport.add_child(self)
	if get_viewport() != viewport:
		return ERR_INVALID_PARAMETER

	var shader := Shader.new()
	shader.code = MATERIAL_CODE
	_material = ShaderMaterial.new()
	_material.shader = shader
	_layers = render_layers
	RenderingServer.call_on_render_thread(_create_buffers.bind(_make_vertices(), _make_indices()))
	RenderingServer.force_sync()
	if not (_vertex_array.is_valid() and _index_array.is_valid() and _color_args.is_valid() and _shadow_args.is_valid()):
		release()
		return ERR_CANT_CREATE

	_terrain = RenderingServer.gpu_driven_terrain_create()
	if not _terrain.is_valid():
		release()
		return ERR_CANT_CREATE
	set_cast_shadows(true)
	RenderingServer.gpu_driven_terrain_set_indirect(_terrain, _color_args, 0, _shadow_args, INDIRECT_COMMAND_BYTES)
	set_terrain_visible(true)
	return OK

func set_terrain_visible(enabled: bool) -> void:
	if _terrain.is_valid():
		RenderingServer.gpu_driven_terrain_set_enabled(_terrain, enabled)

func set_cast_shadows(enabled: bool) -> void:
	if _terrain.is_valid():
		RenderingServer.gpu_driven_terrain_configure(_terrain, _material.get_rid(), _vertex_array, _index_array,
				INDEX_COUNT, _vertex_format, _layers, enabled)

func release() -> void:
	if _terrain.is_valid():
		RenderingServer.gpu_driven_terrain_set_enabled(_terrain, false)
		RenderingServer.free_rid(_terrain)
		_terrain = RID()
	if not _owned_rd.is_empty():
		# Queue RD cleanup after the registration has been removed.
		RenderingServer.call_on_render_thread(_free_buffers)
		RenderingServer.force_sync()
	_material = null

func _exit_tree() -> void:
	release()

static func _make_vertices() -> PackedByteArray:
	var vertices := PackedFloat32Array()
	for row in ROW:
		for col in ROW:
			var x := -4.0 + SPACING * col
			var z := -4.0 + SPACING * row
			# The sun shines towards (+X, -Y, -Z). A ridge west of (2, 0, 2)
			# casts across the lower surface while leaving room for the test sphere.
			var dx := (x - 0.15) / 0.80
			var dz := (z - 3.0) / 2.2
			var crest := exp(-dx * dx - dz * dz)
			var rise := 2.65 * crest
			var slope_x := -2.0 * dx * rise / 0.80
			var slope_z := -2.0 * dz * rise / 2.2
			var normal := Vector3(-slope_x, 1.0, -slope_z).normalized().octahedron_encode()
			var tangent := Vector3(1.0, slope_x, 0.0).normalized().octahedron_encode()
			var color := Color(0.12, 0.28, 0.085).lerp(Color(0.42, 0.25, 0.11), crest)
			# Locations 0, 1 and 3. The clustered scene shader expects an
			# octahedral normal and the uncompressed, sign-packed tangent.
			vertices.append_array(PackedFloat32Array([
				x, -0.20 + rise, z, 1.0,
				normal.x, normal.y, tangent.x, 0.5 + 0.5 * maxf(tangent.y, 1.0 / 32767.0),
				color.r, color.g, color.b, 1.0,
			]))
	return vertices.to_byte_array()

static func _make_indices() -> PackedByteArray:
	var indices := PackedInt32Array()
	for row in CELLS:
		for col in CELLS:
			var a := row * ROW + col
			var b := a + 1
			var c := a + ROW
			var d := c + 1
			# Godot clockwise front faces, seen from above.
			indices.append_array(PackedInt32Array([a, b, c, b, d, c]))
	return indices.to_byte_array()

static func _attribute(location: int, offset: int) -> RDVertexAttribute:
	var attribute := RDVertexAttribute.new()
	attribute.location = location
	attribute.binding = 0
	attribute.format = RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT
	attribute.stride = VERTEX_STRIDE
	attribute.offset = offset
	return attribute

func _own(resource: RID) -> RID:
	if resource.is_valid():
		_owned_rd.append(resource)
	return resource

func _create_buffers(vertices: PackedByteArray, indices: PackedByteArray) -> void:
	var rd := RenderingServer.get_rendering_device()
	var attributes: Array[RDVertexAttribute] = [_attribute(0, 0), _attribute(1, 16), _attribute(3, 32)]
	_vertex_format = rd.vertex_format_create(attributes)
	var vb := _own(rd.vertex_buffer_create(vertices.size(), vertices))
	var ib := _own(rd.index_buffer_create(INDEX_COUNT, RenderingDevice.INDEX_BUFFER_FORMAT_UINT32, indices))
	if not vb.is_valid() or not ib.is_valid():
		return
	_vertex_array = _own(rd.vertex_array_create(ROW * ROW, _vertex_format, [vb]))
	_index_array = _own(rd.index_array_create(ib, 0, INDEX_COUNT))
	# VkDrawIndexedIndirectCommand. The shadow buffer begins with a no-op so
	# its distinct byte offset is exercised as well as its distinct RID.
	var color := PackedInt32Array([INDEX_COUNT, 1, 0, 0, 0]).to_byte_array()
	var shadow := PackedInt32Array([0, 0, 0, 0, 0, INDEX_COUNT, 1, 0, 0, 0]).to_byte_array()
	_color_args = _own(rd.storage_buffer_create(color.size(), color, RenderingDevice.STORAGE_BUFFER_USAGE_DISPATCH_INDIRECT))
	_shadow_args = _own(rd.storage_buffer_create(shadow.size(), shadow, RenderingDevice.STORAGE_BUFFER_USAGE_DISPATCH_INDIRECT))

func _free_buffers() -> void:
	var rd := RenderingServer.get_rendering_device()
	# Release the views before the backing buffers they depend on.
	for index in range(_owned_rd.size() - 1, -1, -1):
		rd.free_rid(_owned_rd[index])
	_owned_rd.clear()
	_vertex_array = RID()
	_index_array = RID()
	_color_args = RID()
	_shadow_args = RID()
	_vertex_format = -1
