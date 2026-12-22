#[compute]
#version 450
// Builds lower-resolution atlas levels.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0, r16f) uniform readonly image2D source_image;
layout(set = 0, binding = 1, r16f) uniform writeonly image2D destination_image;
layout(set = 0, binding = 3, rg16f) uniform writeonly image2D slopes;

layout(binding = 2, std430) restrict readonly buffer TileList { int tiles[]; };
// Aligned tiles reduce to disjoint 1x1 destinations at mip 6.
layout(push_constant) uniform Params {
	int side;
	int full_pass;
	ivec2 padding;
} params;

void main() {
	ivec2 dst = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(dst, ivec2(params.side)))) return;
	if (params.full_pass == 0) {
		int key = tiles[gl_WorkGroupID.z];
		dst += ivec2(key & 255, (key >> 8) & 255) * params.side;
	}
	ivec2 src = dst * 2;

	float a = imageLoad(source_image, src + ivec2(0, 0)).r;
	float b = imageLoad(source_image, src + ivec2(1, 0)).r;
	float c = imageLoad(source_image, src + ivec2(0, 1)).r;
	float d = imageLoad(source_image, src + ivec2(1, 1)).r;

	float average = (a + b + c + d) * 0.25;
	// Cache compression change per source texel within each disjoint 2x2 block.
	imageStore(slopes, dst, vec4(0.5 * vec2((b-a)+(d-c), (c-a)+(d-b)), 0.0, 0.0));

	imageStore(
		destination_image,
		dst,
		vec4(average, 0.0, 0.0, 1.0)
	);
}
