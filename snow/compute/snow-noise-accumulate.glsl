#[compute]
#version 450
// Applies noise-driven snowfall to the atlas.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0, r32f) uniform image2D atlas;

layout(push_constant, std430) uniform Params {
	float amount; // tiny per-tick increase, e.g. 0.001
	float padding0;
	float padding1;
	float padding2;
} params;

void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);

	float current = imageLoad(atlas, pixel).r;
	// Uniform snowfall decreases compression. Zero represents full snow.
	float new_value = clamp(current - params.amount, 0.0, 1.0);

	imageStore(atlas, pixel, vec4(new_value, 0.0, 0.0, 0.0));
}
