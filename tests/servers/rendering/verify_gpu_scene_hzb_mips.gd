extends SceneTree
## Run with a Forward+ window on each backend. Pass the absolute path to
## gpu_scene_hzb.glsl after --. No readback is part of the timed benchmark.

func _initialize() -> void:
	call_deferred("_run")

func _run() -> void:
	var arguments := OS.get_cmdline_user_args()
	if arguments.size() != 1:
		push_error("Pass the absolute path to gpu_scene_hzb.glsl after --.")
		quit(1)
		return
	var rd := RenderingServer.create_local_rendering_device()
	if rd == null:
		push_error("No local RenderingDevice for this backend.")
		quit(1)
		return
	var path := arguments[0]
	var source := FileAccess.get_file_as_string(path).replace("#[compute]", "").replace("#VERSION_DEFINES", "").strip_edges()
	var reducer := shader(rd, source)
	var read_all := shader(rd, """#version 450
layout(local_size_x = 8, local_size_y = 8) in;
layout(set=0,binding=0) uniform sampler2D tower;
layout(set=0,binding=1,std430) writeonly buffer Values { float output_depth[]; };
layout(push_constant,std430) uniform Params { ivec4 values; };
void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(pixel, values.xy))) { return; }
	output_depth[values.z + pixel.y * values.x + pixel.x] = texelFetch(tower, pixel, values.w).r;
}
""")
	if not reducer.is_valid() or not read_all.is_valid():
		rd.free()
		quit(1)
		return
	var reduce_pipeline := rd.compute_pipeline_create(reducer)
	var read_pipeline := rd.compute_pipeline_create(read_all)
	var sampler := rd.sampler_create(RDSamplerState.new())
	var success := true
	for format: int in [RenderingDevice.DATA_FORMAT_D24_UNORM_S8_UINT, RenderingDevice.DATA_FORMAT_D32_SFLOAT_S8_UINT]:
		success = verify(rd, reducer, reduce_pipeline, read_all, read_pipeline, sampler, Vector2i(17, 11), format) and success
	for size: Vector2i in [Vector2i(1, 1), Vector2i(1, 13), Vector2i(13, 1), Vector2i(11, 7), Vector2i(17, 11), Vector2i(511, 289)]:
		success = verify(rd, reducer, reduce_pipeline, read_all, read_pipeline, sampler, size) and success
	rd.free_rid(sampler)
	rd.free_rid(read_pipeline)
	rd.free_rid(reduce_pipeline)
	rd.free_rid(read_all)
	rd.free_rid(reducer)
	rd.free()
	print("HZB mip oracle ", RenderingServer.get_current_rendering_driver_name(), " ", success)
	quit(0 if success else 1)

func shader(rd: RenderingDevice, code: String) -> RID:
	var src := RDShaderSource.new()
	src.source_compute = code
	var spirv := rd.shader_compile_spirv_from_source(src)
	var error := spirv.get_stage_compile_error(RenderingDevice.SHADER_STAGE_COMPUTE)
	if not error.is_empty():
		push_error(error)
		return RID()
	return rd.shader_create_from_spirv(spirv)

func texture(rd: RenderingDevice, size: Vector2i, levels: int, usage: int, data: Array[PackedByteArray] = []) -> RID:
	var format := RDTextureFormat.new()
	format.format = RenderingDevice.DATA_FORMAT_R32_SFLOAT
	format.width = size.x
	format.height = size.y
	format.mipmaps = levels
	format.usage_bits = usage
	return rd.texture_create(format, RDTextureView.new(), data)

func next_pot(value: int) -> int:
	var power := 1
	while power < value:
		power *= 2
	return power

func uniform(type: int, binding: int, rids: Array[RID]) -> RDUniform:
	var item := RDUniform.new()
	item.uniform_type = type
	item.binding = binding
	for rid in rids:
		item.add_id(rid)
	return item

func verify(rd: RenderingDevice, reducer: RID, reduce_pipeline: RID, read_all: RID, read_pipeline: RID, sampler: RID, source_size: Vector2i, native_format: int = -1) -> bool:
	var pixels := PackedFloat32Array()
	pixels.resize(source_size.x * source_size.y)
	for idx in range(pixels.size()):
		pixels[idx] = float(1 + (idx * 13 + idx / source_size.x * 17) % 31) / 32.0
	if pixels.size() > 3:
		pixels[1] = 0.0
		pixels[pixels.size() - 1] = 1.0
		pixels[pixels.size() / 3] = 0.03125
	var source := RID()
	var framebuffer := RID()
	if native_format >= 0:
		var format := RDTextureFormat.new()
		format.format = native_format
		format.width = source_size.x
		format.height = source_size.y
		format.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT
		if not rd.texture_is_format_supported_for_usage(format.format, format.usage_bits):
			print("HZB native depth format skipped as unsupported: ", native_format)
			return true
		source = rd.texture_create(format, RDTextureView.new())
		framebuffer = rd.framebuffer_create([source])
		rd.draw_list_begin(framebuffer, RenderingDevice.DRAW_CLEAR_DEPTH, [], 0.75)
		rd.draw_list_end()
		pixels.fill(0.75)
	else:
		source = texture(rd, source_size, 1, RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT, [pixels.to_byte_array()])
	var base_size := Vector2i(next_pot((source_size.x + 1) / 2), next_pot((source_size.y + 1) / 2))
	var sizes: Array[Vector2i] = [base_size]
	while sizes.back() != Vector2i.ONE:
		var last := sizes[sizes.size() - 1]
		sizes.append(Vector2i(maxi(1, last.x >> 1), maxi(1, last.y >> 1)))
	var tower := texture(rd, base_size, sizes.size(), RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT)
	var expected := PackedFloat32Array()
	var src_size := source_size
	var last_pixels := pixels
	var last_texture := source
	var resources: Array[RID] = []
	for level in range(sizes.size()):
		var size := sizes[level]
		var slice := rd.texture_create_shared_from_slice(RDTextureView.new(), tower, 0, level)
		resources.append(slice)
		var bindings: Array[RDUniform] = [
			uniform(RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 0, [sampler, last_texture]),
			uniform(RenderingDevice.UNIFORM_TYPE_IMAGE, 1, [slice]),
		]
		var set := rd.uniform_set_create(bindings, reducer, 0)
		resources.append(set)
		var compute := rd.compute_list_begin()
		rd.compute_list_bind_compute_pipeline(compute, reduce_pipeline)
		rd.compute_list_bind_uniform_set(compute, set, 0)
		rd.compute_list_dispatch(compute, (size.x + 7) / 8, (size.y + 7) / 8, 1)
		rd.compute_list_end()
		var layer := PackedFloat32Array()
		layer.resize(size.x * size.y)
		for y in range(size.y):
			for x in range(size.x):
				var depth := 1.0
				for dy in range(2):
					for dx in range(2):
						var sy := 0 if src_size.y == 1 else y * 2 + dy
						var sx := 0 if src_size.x == 1 else x * 2 + dx
						depth = minf(depth, last_pixels[sy * src_size.x + sx] if sx < src_size.x and sy < src_size.y else 0.0)
				layer[y * size.x + x] = depth
		expected.append_array(layer)
		last_pixels = layer
		src_size = size
		last_texture = slice
	if framebuffer.is_valid():
		expected.append_array(pixels)
	var buffer := rd.storage_buffer_create(expected.size() * 4)
	var bindings: Array[RDUniform] = [
		uniform(RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 0, [sampler, tower]),
		uniform(RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, 1, [buffer]),
	]
	var read_set := rd.uniform_set_create(bindings, read_all, 0)
	var offset := 0
	for level in range(sizes.size()):
		var size := sizes[level]
		var data := PackedInt32Array([size.x, size.y, offset, level]).to_byte_array()
		var compute := rd.compute_list_begin()
		rd.compute_list_bind_compute_pipeline(compute, read_pipeline)
		rd.compute_list_bind_uniform_set(compute, read_set, 0)
		rd.compute_list_set_push_constant(compute, data, data.size())
		rd.compute_list_dispatch(compute, (size.x + 7) / 8, (size.y + 7) / 8, 1)
		rd.compute_list_end()
		offset += size.x * size.y
	if framebuffer.is_valid():
		rd.draw_list_begin(framebuffer)
		rd.draw_list_end()
		var native_bindings: Array[RDUniform] = [
			uniform(RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 0, [sampler, source]),
			uniform(RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, 1, [buffer]),
		]
		var native_set := rd.uniform_set_create(native_bindings, read_all, 0)
		resources.append(native_set)
		var data := PackedInt32Array([source_size.x, source_size.y, offset, 0]).to_byte_array()
		var compute := rd.compute_list_begin()
		rd.compute_list_bind_compute_pipeline(compute, read_pipeline)
		rd.compute_list_bind_uniform_set(compute, native_set, 0)
		rd.compute_list_set_push_constant(compute, data, data.size())
		rd.compute_list_dispatch(compute, (source_size.x + 7) / 8, (source_size.y + 7) / 8, 1)
		rd.compute_list_end()
	rd.submit()
	rd.sync()
	var actual := rd.buffer_get_data(buffer).to_float32_array()
	var success := actual.size() == expected.size()
	if success:
		for idx in range(expected.size()):
			var tolerance := 0.0 if native_format < 0 else 0.00000012
			if not is_finite(actual[idx]) or absf(actual[idx] - expected[idx]) > tolerance:
				push_error("HZB oracle mismatch %s at %d expected %s got %s" % [source_size, idx, expected[idx], actual[idx]])
				success = false
				break
	rd.free_rid(read_set)
	resources.reverse()
	for rid in resources:
		rd.free_rid(rid)
	rd.free_rid(buffer)
	rd.free_rid(tower)
	if framebuffer.is_valid():
		rd.free_rid(framebuffer)
	rd.free_rid(source)
	print("HZB ", source_size, " format=", native_format, " levels=", sizes.size(), " values=", expected.size(), " match=", success)
	return success
