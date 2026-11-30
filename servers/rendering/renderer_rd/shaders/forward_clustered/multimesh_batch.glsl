#[compute]

#version 450

#VERSION_DEFINES

layout(local_size_x = 32) in;
layout(set = 0, binding = 0, std430) restrict buffer Atlas {
	uvec4 owners[];
};
layout(set = 0, binding = 1, std430) restrict readonly buffer Commands {
	uint commands[];
};
layout(set = 0, binding = 2, std430) restrict readonly buffer Visible {
	uint rows[];
};
layout(set = 0, binding = 3, std430) restrict writeonly buffer BatchCommands {
	uint batch_commands[];
};
layout(push_constant, std430) uniform Params {
	uint owner_count;
	uint levels;
}
params;

void main() {
	uint level = gl_GlobalInvocationID.x;
	if (level >= params.levels) {
		return;
	}
	uint end = 0u;
	for (uint i = 0u; i < params.owner_count; i++) {
		uint index = level * params.owner_count + i;
		uvec4 owner = owners[index];
		uint begin = end;
		end += commands[owner.x * 5u + 1u];
		owners[index] = uvec4(end, begin, owner.z, rows[owner.w]);
	}
	batch_commands[level * 5u + 1u] = end;
}
