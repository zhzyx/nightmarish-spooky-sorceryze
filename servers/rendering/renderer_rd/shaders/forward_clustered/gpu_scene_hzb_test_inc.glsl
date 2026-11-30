layout(set = 0, binding = 5) uniform sampler2D hzb_depth;

layout(set = 0, binding = 6, std140) uniform HZBParams {
	mat4 view;
	mat4 projection;
	ivec4 source_extent_and_levels;
}
hzb;

bool hidden_by_depth(vec3 minimum, vec3 maximum) {
	// The renderer only certifies bounded model, view, and vertex inputs. This
	// view-space envelope covers the different world/modelview multiply orders.
	const float view_error = 0.03125;
	const float depth_guard = 0.00006103515625;
	mat4 absolute_projection = mat4(abs(hzb.projection[0]), abs(hzb.projection[1]),
			abs(hzb.projection[2]), abs(hzb.projection[3]));
	vec4 view_interval_error = absolute_projection * vec4(vec3(view_error), 0.0);
	vec2 minimum_ndc = vec2(1.0);
	vec2 maximum_ndc = vec2(-1.0);
	float nearest_depth = 0.0;
	for (uint corner = 0u; corner < 8u; ++corner) {
		bvec3 upper = notEqual(uvec3(corner) & uvec3(1u, 2u, 4u), uvec3(0u));
		vec4 view_position = hzb.view * vec4(mix(minimum, maximum, upper), 1.0);
		vec4 clip = hzb.projection * view_position;
		// Bound dot product and interval arithmetic rounding before division.
		vec4 error = view_interval_error + (absolute_projection * abs(view_position) + view_interval_error) * 0.000002;
		vec4 lo = clip - error;
		vec4 hi = clip + error;
		if (any(isnan(lo)) || any(isnan(hi)) || any(isinf(lo)) || any(isinf(hi)) ||
				lo.w <= 0.0 || lo.z <= 0.0 || hi.z >= lo.w) {
			return false;
		}
		minimum_ndc = min(minimum_ndc, min(lo.xy / vec2(lo.w), lo.xy / vec2(hi.w)));
		maximum_ndc = max(maximum_ndc, max(hi.xy / vec2(lo.w), hi.xy / vec2(hi.w)));
		nearest_depth = max(nearest_depth, hi.z / lo.w);
	}
	if (any(lessThanEqual(minimum_ndc, vec2(-1.0))) || any(greaterThanEqual(maximum_ndc, vec2(1.0)))) {
		return false;
	}
	ivec2 size = hzb.source_extent_and_levels.xy;
	vec2 low_pixel = (minimum_ndc * 0.5 + 0.5) * vec2(size);
	vec2 high_pixel = (maximum_ndc * 0.5 + 0.5) * vec2(size);
	// Cover conversion to window coordinates, hardware subpixel snapping, and
	// pixel-center edge rules. Uncertain edge rectangles stay visible.
	ivec2 lo = ivec2(floor(low_pixel - 1.0));
	ivec2 hi = ivec2(ceil(high_pixel + 1.0)) - 1;
	if (any(lessThan(lo, ivec2(0))) || any(greaterThanEqual(hi, size))) {
		return false;
	}
	for (int mip = 0; mip < hzb.source_extent_and_levels.z; ++mip) {
		lo >>= 1;
		hi >>= 1;
		if (any(greaterThan(hi - lo, ivec2(1)))) {
			continue;
		}
		float depth = min(min(texelFetch(hzb_depth, lo, mip).r, texelFetch(hzb_depth, hi, mip).r),
				min(texelFetch(hzb_depth, ivec2(lo.x, hi.y), mip).r,
						texelFetch(hzb_depth, ivec2(hi.x, lo.y), mip).r));
		return nearest_depth + depth_guard < depth;
	}
	return false;
}
