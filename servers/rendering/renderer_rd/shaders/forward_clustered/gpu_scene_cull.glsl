#[compute]

#version 450

#VERSION_DEFINES

const uint TILE_SIZE = 64u;
const uint CULL_FRUSTUM = 1u;
#ifdef HZB_CULL
const uint CULL_HZB = 2u;
#endif
layout(local_size_x = 64) in;

struct Candidate {
	uint source_index;
	uint source_ordinal;
#ifdef RESIDENT_BOUNDS
	uint bounds_slot;
#else
	float minimum[3];
	float maximum[3];
#endif
	uint cull;
};

#ifdef RESIDENT_BOUNDS
struct ResidentBounds {
	float minimum[3];
	float maximum[3];
	uint valid;
};

layout(set = 0, binding = 4, std430) readonly buffer BoundsTable {
	ResidentBounds values[];
}
bounds_table;
#endif

struct Batch {
	uint first_candidate;
	uint candidate_count;
	uint index_count;
	uint first_index;
	int base_vertex;
};

struct IndexedArgs {
	uint index_count;
	uint instance_count;
	uint first_index;
	int base_vertex;
	uint first_instance;
};

layout(set = 0, binding = 0, std430) readonly buffer Candidates {
	Candidate values[];
}
candidates;

layout(set = 0, binding = 1, std430) readonly buffer Batches {
	Batch values[];
}
batches;

layout(set = 0, binding = 2, std430) writeonly buffer Remap {
	uvec2 values[];
}
remap;

layout(set = 0, binding = 3, std430) writeonly buffer DrawArgs {
	IndexedArgs values[];
}
draw_args;

layout(push_constant, std430) uniform Params {
	vec4 planes[6];
}
params;

#ifdef HZB_CULL
#include "gpu_scene_hzb_test_inc.glsl"
#endif

shared uint scan_values[TILE_SIZE];

bool visible(Candidate candidate) {
	if ((candidate.cull & CULL_FRUSTUM) == 0u) {
		return true;
	}
#ifdef RESIDENT_BOUNDS
	if (candidate.bounds_slot >= uint(bounds_table.values.length())) {
		return true;
	}
	ResidentBounds bounds = bounds_table.values[candidate.bounds_slot];
	if (bounds.valid == 0u) {
		return true;
	}
	vec3 minimum = vec3(bounds.minimum[0], bounds.minimum[1], bounds.minimum[2]);
	vec3 maximum = vec3(bounds.maximum[0], bounds.maximum[1], bounds.maximum[2]);
#else
	vec3 minimum = vec3(candidate.minimum[0], candidate.minimum[1], candidate.minimum[2]);
	vec3 maximum = vec3(candidate.maximum[0], candidate.maximum[1], candidate.maximum[2]);
#endif
	if (any(isnan(minimum)) || any(isnan(maximum)) || any(isinf(minimum)) || any(isinf(maximum)) ||
			any(greaterThan(minimum, maximum))) {
		return true;
	}

	bool outside = false;
	for (uint i = 0u; i < 6u; ++i) {
		vec4 plane = params.planes[i];
		vec3 support = mix(minimum, maximum, greaterThanEqual(plane.xyz, vec3(0.0)));
		vec3 terms = plane.xyz * support;
		float distance = terms.x + terms.y + terms.z + plane.w;
		// Use the scale before cancellation to keep near-plane numerical uncertainty visible.
		float error_bound = (dot(abs(terms), vec3(1.0)) + abs(plane.w)) * 0.000002 + 1e-20;
		if (isnan(distance) || isinf(distance) || isinf(error_bound) ||
				all(equal(plane.xyz, vec3(0.0)))) {
			return true;
		}
		outside = outside || distance < -error_bound;
	}
	if (outside) {
		return false;
	}
#ifdef HZB_CULL
	if ((candidate.cull & CULL_HZB) != 0u && hidden_by_depth(minimum, maximum)) {
		return false;
	}
#endif
	return true;
}

void main() {
	uint batch_index = gl_WorkGroupID.x;
	uint lane = gl_LocalInvocationIndex;
	Batch batch = batches.values[batch_index];
	uint num_visible = 0u;

	for (uint tile = 0u; tile < batch.candidate_count; tile += TILE_SIZE) {
		uint offset = tile + lane;
		uvec2 source = uvec2(0u);
		bool keep = false;
		if (offset < batch.candidate_count) {
			Candidate candidate = candidates.values[batch.first_candidate + offset];
			source = uvec2(candidate.source_index, candidate.source_ordinal);
			keep = visible(candidate);
		}
		scan_values[lane] = keep ? 1u : 0u;
		barrier();
		for (uint step = 1u; step < TILE_SIZE; step <<= 1u) {
			uint preceding = lane >= step ? scan_values[lane - step] : 0u;
			barrier();
			scan_values[lane] += preceding;
			barrier();
		}
		if (keep) {
			uint index = batch.first_candidate + num_visible + scan_values[lane] - 1u;
			remap.values[index] = source;
		}
		num_visible += scan_values[TILE_SIZE - 1u];
		// All lanes must read the final count before any lane starts another tile.
		barrier();
	}

	if (lane == 0u) {
		draw_args.values[batch_index] = IndexedArgs(batch.index_count, num_visible, batch.first_index, batch.base_vertex, 0u);
	}
}
