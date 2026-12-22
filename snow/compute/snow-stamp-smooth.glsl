#[compute]
#version 450
// Filters stamps for the displayed surface.

layout(local_size_x = 8, local_size_y = 8) in;

layout(r32f, binding = 0) uniform image2D target_atlas;
layout(r16f, binding = 1) uniform image2D displayed_atlas;

layout(binding = 2, std430) restrict readonly buffer TileList { int tiles[]; };
// Mode 0 indexes sparse tiles. Modes 1 and 2 blend or copy the full atlas.
layout(push_constant) uniform Params {
	float speed;
	float damping;
	float rebase;
	float mode;
	vec4 offset;
} params;

void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	bool exact_copy = params.mode == 2.0;
	if (params.mode == 0.0) {
		int key = tiles[gl_WorkGroupID.z];
		pixel += ivec2(key & 255, (key >> 8) & 255) * 64;
		exact_copy = (key & 65536) != 0;
	}
	float target = imageLoad(target_atlas, pixel).r;
	if (params.rebase != 0.0) {
		target = clamp(target - params.rebase, 0.0, 1.0);
		imageStore(target_atlas, pixel, vec4(target));
	}
	// Clamp before blending so filled snow cannot delay a new impact.
	target = max(target, params.offset.x);
	float result = target;
	if (!exact_copy) {
		float current = max(imageLoad(displayed_atlas, pixel).r - params.rebase, params.offset.x);
		float gap = target - current;
		result = current + gap / (1.0 + abs(gap) * params.damping) * params.speed;
	}
	imageStore(displayed_atlas, pixel, vec4(result));
}
