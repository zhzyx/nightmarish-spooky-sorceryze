#[compute]

#version 450

#VERSION_DEFINES

layout(local_size_x = 64) in;

layout(set = 0, binding = 0, std430) readonly buffer Transforms {
	vec4 rows[];
}
transforms;
layout(set = 0, binding = 1, std430) readonly buffer Edges {
	float values[];
}
edges;
layout(set = 0, binding = 2, std430) buffer Visible {
	uint ids[];
}
visible;
layout(set = 0, binding = 3, std430) buffer Commands {
	uint words[];
}
commands;
layout(set = 0, binding = 4, std430) buffer Scratch {
	uint values[];
}
scratch;

#ifdef HZB_CULL
#include "gpu_scene_hzb_test_inc.glsl"
#endif

#ifdef INSTANCE_CULL
layout(set = 0, binding = 7, std140) uniform CullParams {
	vec4 planes[6];
	vec4 camera_distance;
}
cull;
#endif

const uint CULLED = 0xffffffffu;
const uint ORTHOGONAL = 1u;
const uint CULL_DISTANCE = 2u;
const uint CULL_FRUSTUM = 4u;
const uint CULL_HZB = 8u;

layout(push_constant, std430) uniform Params {
	vec4 owner_rows[3];
	vec4 center_bias;
	vec4 extent_threshold;
	vec4 camera_multiplier;
	uint count;
	uint stride;
	uint first_command;
	uint first_row;
	uint transform_offset;
	uint levels;
	uint flags;
	uint phase;
}
params;

#ifdef INSTANCE_CULL
bool finite_vec3(vec3 value) {
	return !any(isnan(value)) && !any(isinf(value));
}

mat3 absolute_basis(mat3 basis) {
	return mat3(abs(basis[0]), abs(basis[1]), abs(basis[2]));
}

vec3 affine_error(mat4 owner, mat4 local) {
	// Include the magnitude before cancellation in both affine multiplies and
	// the construction of the local center and extent.
	vec3 local_magnitude = abs(params.center_bias.xyz) + params.extent_threshold.xyz;
	vec3 instance_magnitude = absolute_basis(mat3(local)) * local_magnitude + abs(local[3].xyz);
	return (absolute_basis(mat3(owner)) * instance_magnitude + abs(owner[3].xyz)) * 0.000002 + vec3(1e-20);
}

#ifdef HZB_CULL
bool bounded_model(mat4 model) {
	return all(lessThanEqual(abs(model[0].xyz), vec3(8.0))) &&
			all(lessThanEqual(abs(model[1].xyz), vec3(8.0))) &&
			all(lessThanEqual(abs(model[2].xyz), vec3(8.0))) &&
			all(lessThanEqual(abs(model[3].xyz), vec3(512.0)));
}
#endif

bool reject_instance(mat4 owner, mat4 local, mat4 model, vec3 center, vec3 extent) {
	if ((params.flags & (CULL_DISTANCE | CULL_FRUSTUM | CULL_HZB)) == 0u) {
		return false;
	}
	vec3 expanded_extent = extent + affine_error(owner, local);
	if (!finite_vec3(center) || !finite_vec3(expanded_extent) ||
			any(lessThan(extent, vec3(0.0)))) {
		return false;
	}
	if ((params.flags & CULL_DISTANCE) != 0u) {
		vec3 camera = cull.camera_distance.xyz;
		vec3 distance_error = (abs(center) + abs(camera) + expanded_extent) * 0.000002 + vec3(1e-20);
		vec3 delta = max(abs(center - camera) - expanded_extent - distance_error, vec3(0.0));
		float minimum_distance = length(delta);
		float distance_limit = cull.camera_distance.w;
		if (!isnan(minimum_distance) && !isinf(minimum_distance) &&
				minimum_distance > distance_limit + distance_limit * 0.000002) {
			return true;
		}
	}
	vec3 minimum = center - expanded_extent;
	vec3 maximum = center + expanded_extent;
	if (!finite_vec3(minimum) || !finite_vec3(maximum)) {
		return false;
	}
	if ((params.flags & CULL_FRUSTUM) != 0u) {
		bool outside = false;
		vec3 magnitude = abs(center) + expanded_extent + abs(cull.camera_distance.xyz);
		float max_magnitude = max(magnitude.x, max(magnitude.y, magnitude.z));
		for (uint i = 0u; i < 6u; ++i) {
			vec4 plane = cull.planes[i];
			vec3 support = mix(minimum, maximum, greaterThanEqual(plane.xyz, vec3(0.0)));
			vec3 terms = plane.xyz * support;
			float distance = terms.x + terms.y + terms.z + plane.w;
			// Account for cancellation when transforming both the plane and the
			// vertex, including components mixed by the camera basis.
			float error = (dot(abs(plane.xyz), vec3(max_magnitude)) + abs(plane.w)) * 0.000002 + 1e-20;
			if (isnan(distance) || isinf(distance) || isnan(error) || isinf(error)) {
				return false;
			}
			outside = outside || distance < -error;
		}
		if (outside) {
			return true;
		}
	}
#ifdef HZB_CULL
	if ((params.flags & CULL_HZB) != 0u && bounded_model(local) && bounded_model(model)) {
		// The shader may compose view and owner before the instance transform.
		return hidden_by_depth(minimum, maximum);
	}
#endif
	return false;
}
#endif

uint classify(uint source_id) {
	if (params.levels == 1u && (params.flags & (CULL_DISTANCE | CULL_FRUSTUM | CULL_HZB)) == 0u) {
		return 0u;
	}
	uint offset = (params.transform_offset + source_id) * params.stride;
	mat4 local = transpose(mat4(transforms.rows[offset], transforms.rows[offset + 1],
			transforms.rows[offset + 2], vec4(0, 0, 0, 1)));
	mat4 owner = transpose(mat4(params.owner_rows[0], params.owner_rows[1], params.owner_rows[2], vec4(0, 0, 0, 1)));
	mat4 model = owner * local;
	mat3 basis = mat3(model);
	float scale = max(length(basis[0]), max(length(basis[1]), length(basis[2])));
	vec3 center = (model * vec4(params.center_bias.xyz, 1.0)).xyz;
	vec3 extent = mat3(abs(basis[0]), abs(basis[1]), abs(basis[2])) * params.extent_threshold.xyz;
#ifdef INSTANCE_CULL
	if (reject_instance(owner, local, model, center, extent)) {
		return CULLED;
	}
#endif
	if (params.levels == 1u) {
		return 0u;
	}
	float distance_to_box = (params.flags & ORTHOGONAL) != 0u ? 1.0 : length(max(abs(center - params.camera_multiplier.xyz) - extent, vec3(0.0)));
	float distance_threshold = distance_to_box * params.camera_multiplier.w;
	uint lod = 0u;
	for (uint i = 1u; i < params.levels; ++i) {
		float projected_edge = edges.values[params.first_command + i] * (scale * params.center_bias.w) / distance_threshold;
		if (projected_edge > params.extent_threshold.w) {
			break;
		}
		lod = i;
	}
	return lod;
}

// Stable compaction: classify once per instance, scan per-tile counts, then scatter.
// The original MultiMesh index stays available to INSTANCE_ID and custom data.
shared uint tile_lods[64];

void main() {
	uint tile_count = (params.count + 63u) / 64u;
	uint id = gl_GlobalInvocationID.x;
	uint lane = gl_LocalInvocationIndex;
	uint tile = gl_WorkGroupID.x;
	uint counts_base = params.count * 2u;
	if (params.phase == 1u) {
		if (id < params.levels) {
			uint base = params.first_row + params.levels;
			for (uint level = 0u; level < id; ++level) {
				base += commands.words[5u * (params.first_command + level) + 1u];
			}
			bool identity = commands.words[5u * (params.first_command + id) + 1u] == params.count;
			visible.ids[params.first_row + id] = identity ? 0xffffffffu : base;
			if (identity) {
				return;
			}
			uint total = 0u;
			for (uint i = 0u; i < tile_count; ++i) {
				uint index = counts_base + id * tile_count + i;
				uint size = scratch.values[index];
				scratch.values[index] = total;
				total += size;
			}
		}
		return;
	}
	if (params.phase == 0u) {
		uint lod = id < params.count ? classify(id) : CULLED;
		tile_lods[lane] = lod;
		barrier();
		if (id < params.count) {
			uint rank = 0u;
			if (lod != CULLED) {
				for (uint i = 0u; i < lane; ++i) {
					rank += uint(tile_lods[i] == lod);
				}
			}
			scratch.values[id * 2u] = lod;
			scratch.values[id * 2u + 1u] = rank;
		}
		for (uint level = lane; level < params.levels; level += 64u) {
			uint size = 0u;
			for (uint i = 0u; i < 64u; ++i) {
				size += uint(tile_lods[i] == level);
			}
			scratch.values[counts_base + level * tile_count + tile] = size;
			if (size > 0u) {
				atomicAdd(commands.words[5u * (params.first_command + level) + 1u], size);
			}
		}
	} else if (id < params.count) {
		uint lod = scratch.values[id * 2u];
		if (lod == CULLED) {
			return;
		}
		uint rank = scratch.values[id * 2u + 1u];
		uint base = visible.ids[params.first_row + lod];
		if (base != 0xffffffffu) {
			visible.ids[base + scratch.values[counts_base + lod * tile_count + tile] + rank] = id;
		}
	}
}
