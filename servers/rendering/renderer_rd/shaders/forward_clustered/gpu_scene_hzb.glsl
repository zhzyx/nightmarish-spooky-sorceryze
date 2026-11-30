#[compute]

#version 450

#VERSION_DEFINES

layout(local_size_x = 8, local_size_y = 8) in;

layout(set = 0, binding = 0) uniform sampler2D previous_depth;
layout(r32f, set = 0, binding = 1) uniform writeonly image2D furthest_depth;

float load_depth(ivec2 pixel, ivec2 extent) {
	// A collapsed axis covers its sole pixel. All other padding represents a hole.
	pixel = mix(pixel, min(pixel, ivec2(0)), equal(extent, ivec2(1)));
	if (any(greaterThanEqual(pixel, extent))) {
		return 0.0;
	}
	float depth = texelFetch(previous_depth, pixel, 0).r;
	return depth >= 0.0 && depth <= 1.0 ? depth : 0.0;
}

void main() {
	ivec2 destination = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(destination, imageSize(furthest_depth)))) {
		return;
	}
	ivec2 extent = textureSize(previous_depth, 0);
	ivec2 origin = destination * 2;
	float top = min(load_depth(origin, extent), load_depth(origin + ivec2(1, 0), extent));
	float bottom = min(load_depth(origin + ivec2(0, 1), extent), load_depth(origin + ivec2(1, 1), extent));
	imageStore(furthest_depth, destination, vec4(min(top, bottom)));
}
