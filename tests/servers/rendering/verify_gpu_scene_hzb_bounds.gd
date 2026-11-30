extends SceneTree
## Pass the absolute production gpu_scene_cull.glsl path after --.

func _initialize() -> void:
	run.call_deferred()

func run() -> void:
	var args := OS.get_cmdline_user_args()
	var rd := RenderingServer.create_local_rendering_device()
	if rd == null or args.size() != 1:
		push_error("Requires a desktop RD and the production shader path.")
		quit(1)
		return
	var source := FileAccess.get_file_as_string(args[0]).replace("#[compute]", "").strip_edges()
	var passed := true
	for resident in [false, true]:
		passed = verify(rd, source, resident) and passed
	rd.free()
	quit(0 if passed else 1)

func uniform(kind: int, binding: int, ids: Array[RID]) -> RDUniform:
	var result := RDUniform.new()
	result.uniform_type = kind
	result.binding = binding
	for id in ids:
		result.add_id(id)
	return result

func verify(rd: RenderingDevice, source: String, resident: bool) -> bool:
	var shader_source := RDShaderSource.new()
	var defines := "#define HZB_CULL\n"
	if resident:
		defines += "#define RESIDENT_BOUNDS\n"
	shader_source.source_compute = source.replace("#VERSION_DEFINES", defines)
	var spirv := rd.shader_compile_spirv_from_source(shader_source)
	var error := spirv.get_stage_compile_error(RenderingDevice.SHADER_STAGE_COMPUTE)
	if !error.is_empty():
		push_error(error)
		return false
	var shader := rd.shader_create_from_spirv(spirv)
	var pipeline := rd.compute_pipeline_create(shader)
	# Columns are (center, box half extent, cull flags, expected visible).
	# A constant wall at view Z=-2 contains one uncovered pixel at the screen center.
	var cases := [
		[Vector3(1.4, 0, -4), 0.04, 3, false], # behind the wall
		[Vector3(0, 0, -4), 0.04, 3, true], # background in the covered rectangle
		[Vector3(0.7, 0, -2), 0.0, 3, true], # equal reverse-Z
		[Vector3(0.7, 0, -2.001), 0.0, 3, true], # within projection error
		[Vector3(0.5, 0, -1.5), 0.03, 3, true], # ahead of wall
		[Vector3(0.2, 0, -1), 0.1, 3, true], # crosses near clip
		[Vector3(0, 0, 0), 0.25, 3, true], # camera inside box
		[Vector3(3.98, 0, -4), 0.08, 3, true], # overlaps screen boundary
		[Vector3(1.4, 0, -4), 0.04, 1, true], # frustum only
		[Vector3(1.4, 0, -4), 0.04, 0, true], # untrusted
		[Vector3(NAN, 0, -4), 0.04, 3, true], # invalid box
		[Vector3(-1.4, 0, -4), 0.04, 3, false], # opposite side of hole
	]
	var missing_slot := -1
	var retired_slot := -1
	if resident:
		missing_slot = cases.size()
		cases.append([Vector3(1.4, 0, -4), 0.04, 3, true])
		retired_slot = cases.size()
		cases.append([Vector3(1.4, 0, -4), 0.04, 3, true])
	var candidates := PackedByteArray()
	var bounds := PackedByteArray()
	var stride := 16 if resident else 36
	candidates.resize(stride * cases.size())
	bounds.resize(28 * cases.size())
	var expected := PackedInt32Array()
	for i in cases.size():
		var center: Vector3 = cases[i][0]
		var radius: float = cases[i][1]
		candidates.encode_u32(i * stride, i + 11)
		candidates.encode_u32(i * stride + 4, i + 78)
		candidates.encode_u32((i + 1) * stride - 4, cases[i][2])
		if resident:
			candidates.encode_u32(i * stride + 8, cases.size() if i == missing_slot else i)
			bounds.encode_u32(i * 28 + 24, 0 if i == retired_slot else 1)
		for k in 3:
			if resident:
				bounds.encode_float(i * 28 + 4 * k, center[k] - radius)
				bounds.encode_float(i * 28 + 12 + 4 * k, center[k] + radius)
			else:
				candidates.encode_float(i * stride + 8 + 4 * k, center[k] - radius)
				candidates.encode_float(i * stride + 20 + 4 * k, center[k] + radius)
		if cases[i][3]:
			expected.append_array(PackedInt32Array([i + 11, i + 78]))
	var batch := PackedInt32Array([0, cases.size(), 3, 0, 0]).to_byte_array()
	var buffers: Array[RID] = [rd.storage_buffer_create(candidates.size(), candidates), rd.storage_buffer_create(20, batch),
			rd.storage_buffer_create(cases.size() * 8), rd.storage_buffer_create(20)]
	if resident:
		buffers.append(rd.storage_buffer_create(bounds.size(), bounds))
	var uniforms: Array[RDUniform] = []
	for i in buffers.size():
		uniforms.append(uniform(RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, i, [buffers[i]]))
	var format := RDTextureFormat.new()
	format.format = RenderingDevice.DATA_FORMAT_R32_SFLOAT
	format.width = 32
	format.height = 32
	format.mipmaps = 6
	format.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
	var mip_data := PackedFloat32Array()
	for level in format.mipmaps:
		var width := 32 >> level
		var values := PackedFloat32Array()
		values.resize(width * width)
		values.fill(0.5)
		values[(16 >> level) * width + (16 >> level)] = 0.0
		mip_data.append_array(values)
	var tower := rd.texture_create(format, RDTextureView.new(), [mip_data.to_byte_array()])
	var sampler := rd.sampler_create(RDSamplerState.new())
	uniforms.append(uniform(RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 5, [sampler, tower]))
	# Identity view. Perspective maps clip Z to 1 and clip W to -view.z.
	var params := PackedFloat32Array([1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1,
			1,0,0,0, 0,1,0,0, 0,0,0,-1, 0,0,1,0]).to_byte_array()
	params.append_array(PackedInt32Array([64,64,6,0]).to_byte_array())
	var ubo := rd.uniform_buffer_create(params.size(), params)
	uniforms.append(uniform(RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER, 6, [ubo]))
	var set_id := rd.uniform_set_create(uniforms, shader, 0)
	var planes := PackedFloat32Array([1,0,0,100,-1,0,0,100,0,1,0,100,0,-1,0,100,0,0,1,100,0,0,-1,100]).to_byte_array()
	var list := rd.compute_list_begin()
	rd.compute_list_bind_compute_pipeline(list, pipeline)
	rd.compute_list_bind_uniform_set(list, set_id, 0)
	rd.compute_list_set_push_constant(list, planes, planes.size())
	rd.compute_list_dispatch(list, 1, 1, 1)
	rd.compute_list_end()
	rd.submit()
	rd.sync()
	var count := rd.buffer_get_data(buffers[3]).decode_u32(4)
	var actual := rd.buffer_get_data(buffers[2]).to_int32_array().slice(0, 2 * count)
	rd.free_rid(set_id)
	for id in buffers + [ubo, sampler, tower, pipeline, shader]:
		rd.free_rid(id)
	if actual != expected:
		push_error("Expected %s, got %s" % [expected, actual])
		return false
	print("HZB bounds PASS backend=%s resident=%s cases=%d visible=%d remap_words=%d" % [
			RenderingServer.get_current_rendering_driver_name(), resident, cases.size(), count, actual.size()])
	return true
