extends SceneTree
## Pass the absolute path of gpu_scene_cull.glsl after --.

const GUARD := 0xA5
const COUNTS := [0, 3, 5, 131, 68, 1]
const CANDIDATE_BYTES := 36
const BATCH_BYTES := 20
const REMAP_BYTES := 8
const ARGUMENT_BYTES := 20

func _initialize() -> void:
	call_deferred("_run")

func _run() -> void:
	var arguments := OS.get_cmdline_user_args()
	if arguments.size() != 1:
		_fail("Expected the culling shader path after --.")
		quit(1)
		return
	var rd := RenderingServer.create_local_rendering_device()
	if rd == null:
		_fail("No local rendering device.")
		quit(1)
		return
	var success := _verify(rd, arguments[0])
	rd.free()
	if success:
		quit(0)
	else:
		quit(1)

func _verify(rd: RenderingDevice, path: String) -> bool:
	var source := RDShaderSource.new()
	source.source_compute = FileAccess.get_file_as_string(path).replace("#[compute]", "").replace("#VERSION_DEFINES", "").strip_edges()
	var spirv := rd.shader_compile_spirv_from_source(source)
	if spirv == null:
		return _fail("Shader source could not be compiled.")
	var error := spirv.get_stage_compile_error(RenderingDevice.SHADER_STAGE_COMPUTE)
	if not error.is_empty():
		return _fail(error)
	var shader := rd.shader_create_from_spirv(spirv)
	if not shader.is_valid():
		return _fail("Shader creation failed.")
	var pipeline := rd.compute_pipeline_create(shader)
	if not pipeline.is_valid():
		rd.free_rid(shader)
		return _fail("Pipeline creation failed.")

	var candidate_count := 0
	for count in COUNTS:
		candidate_count += int(count)
	var candidates := PackedByteArray()
	candidates.resize(candidate_count * CANDIDATE_BYTES)
	var batches := PackedByteArray()
	batches.resize(COUNTS.size() * BATCH_BYTES)
	var remap := PackedByteArray()
	remap.resize((candidate_count + 3) * REMAP_BYTES)
	remap.fill(GUARD)
	var args := PackedByteArray()
	args.resize((COUNTS.size() + 2) * ARGUMENT_BYTES)
	args.fill(GUARD)
	var expected_remap := remap.duplicate()
	var expected_args := args.duplicate()
	var first := 0
	var expected_counts: Array[int] = []
	for batch in range(COUNTS.size()):
		var count: int = COUNTS[batch]
		var base := batch * BATCH_BYTES
		var index_count := 6 + batch * 3
		var first_index := 4 + batch * 7
		var base_vertex := -batch * 11
		batches.encode_u32(base, first)
		batches.encode_u32(base + 4, count)
		batches.encode_u32(base + 8, index_count)
		batches.encode_u32(base + 12, first_index)
		batches.encode_s32(base + 16, base_vertex)
		var survivors := 0
		for lane in range(count):
			var index := first + lane
			var source_index := 1000 + index * 3
			var source_ordinal := (lane + 1) % 17
			var center_x := 0.25
			if batch == 2 or batch == 3 and lane % 3 != 1 or batch == 4:
				center_x = 10.0
			var minimum := center_x - 0.25
			var maximum := center_x + 0.25
			var should_cull := not (batch == 4 and lane % 4 == 3)
			if batch == 3 and lane in [63, 64, 127, 128]:
				minimum = 1.0
				maximum = 1.25
			if batch == 5:
				minimum = NAN
				maximum = 10.0
			var candidate := index * CANDIDATE_BYTES
			candidates.encode_u32(candidate, source_index)
			candidates.encode_u32(candidate + 4, source_ordinal)
			candidates.encode_float(candidate + 8, minimum)
			candidates.encode_float(candidate + 20, maximum)
			candidates.encode_u32(candidate + 32, int(should_cull))
			# These fixtures vary only on X. The reference checks the two X planes
			# independently of the workgroup scan and retains invalid bounds.
			var valid := is_finite(minimum) and is_finite(maximum) and minimum <= maximum
			if not should_cull or not valid or (minimum <= 1.0 and maximum >= -1.0):
				var destination := (first + survivors) * REMAP_BYTES
				expected_remap.encode_u32(destination, source_index)
				expected_remap.encode_u32(destination + 4, source_ordinal)
				survivors += 1
		expected_counts.append(survivors)
		expected_args.encode_u32(base, index_count)
		expected_args.encode_u32(base + 4, survivors)
		expected_args.encode_u32(base + 8, first_index)
		expected_args.encode_s32(base + 12, base_vertex)
		expected_args.encode_u32(base + 16, 0)
		first += count

	var buffers: Array[RID] = [
		rd.storage_buffer_create(candidates.size(), candidates),
		rd.storage_buffer_create(batches.size(), batches),
		rd.storage_buffer_create(remap.size(), remap),
		rd.storage_buffer_create(args.size(), args, RenderingDevice.STORAGE_BUFFER_USAGE_DISPATCH_INDIRECT),
	]
	var uniforms: Array[RDUniform] = []
	for binding in range(buffers.size()):
		var uniform := RDUniform.new()
		uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
		uniform.binding = binding
		uniform.add_id(buffers[binding])
		uniforms.append(uniform)
	var uniform_set := rd.uniform_set_create(uniforms, shader, 0)
	if not uniform_set.is_valid():
		_release(rd, shader, pipeline, buffers)
		return _fail("Uniform set creation failed.")

	var planes := PackedFloat32Array([
		1, 0, 0, 1, -1, 0, 0, 1,
		0, 1, 0, 1, 0, -1, 0, 1,
		0, 0, 1, 1, 0, 0, -1, 1,
	]).to_byte_array()
	var compute_list := rd.compute_list_begin()
	rd.compute_list_bind_compute_pipeline(compute_list, pipeline)
	rd.compute_list_bind_uniform_set(compute_list, uniform_set, 0)
	rd.compute_list_set_push_constant(compute_list, planes, planes.size())
	rd.compute_list_dispatch(compute_list, COUNTS.size(), 1, 1)
	rd.compute_list_end()
	rd.submit()
	rd.sync()
	var actual_remap := rd.buffer_get_data(buffers[2])
	var actual_args := rd.buffer_get_data(buffers[3])
	rd.free_rid(uniform_set)
	_release(rd, shader, pipeline, buffers)
	var remap_matches := _compare("remap", expected_remap, actual_remap)
	var args_match := _compare("args", expected_args, actual_args)
	if not remap_matches or not args_match:
		return false
	print("GPU_SCENE_COMPUTE_PASS driver=%s device=%s candidates=%d survivors=%s remap_words=%d args_words=%d" % [
		RenderingServer.get_current_rendering_driver_name(), rd.get_device_name(), candidate_count, expected_counts,
		actual_remap.size() / 4, actual_args.size() / 4,
	])
	return true

func _compare(label: String, expected: PackedByteArray, actual: PackedByteArray) -> bool:
	if actual.size() != expected.size():
		return _fail("%s size: expected %d, got %d." % [label, expected.size(), actual.size()])
	for offset in range(0, expected.size(), 4):
		var expected_word := expected.decode_u32(offset)
		var actual_word := actual.decode_u32(offset)
		if actual_word != expected_word:
			return _fail("%s at byte %d: expected 0x%08x, got 0x%08x." % [label, offset, expected_word, actual_word])
	return true

func _release(rd: RenderingDevice, shader: RID, pipeline: RID, buffers: Array[RID]) -> void:
	for buffer in buffers:
		if buffer.is_valid():
			rd.free_rid(buffer)
	rd.free_rid(pipeline)
	rd.free_rid(shader)

func _fail(message: String) -> bool:
	push_error("GPU_SCENE_COMPUTE_FAIL " + message)
	return false
