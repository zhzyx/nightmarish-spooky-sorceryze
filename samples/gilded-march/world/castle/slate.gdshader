shader_type spatial;
render_mode cull_disabled;

void fragment() {
	vec2 grid = UV * vec2(6.2, 9.0);
	vec2 footprint = max(fwidth(grid), vec2(0.001));
	float row = floor(grid.y);
	grid.x += 0.5 * mod(row, 2.0);
	vec2 tile = floor(grid);
	vec2 cell = fract(grid);
	float variation = fract(sin(dot(tile, vec2(13.31, 73.17))) * 4365.72);
	float edge_x = min(cell.x, 1.0 - cell.x);
	float edge_y = min(cell.y, 1.0 - cell.y);
	float joint_x = 1.0 - smoothstep(0.015, 0.035 + footprint.x, edge_x);
	float joint_y = 1.0 - smoothstep(0.025, 0.055 + footprint.y, edge_y);
	float resolved = 1.0 - smoothstep(0.16, 0.75, max(footprint.x, footprint.y));
	float lightness = 1.0 + resolved * ((variation - 0.5) * 0.24 - max(joint_x, joint_y) * 0.35);
	ALBEDO = vec3(0.065, 0.10, 0.106) * lightness;
	ROUGHNESS = 0.78;
}
