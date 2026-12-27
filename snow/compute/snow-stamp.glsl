#[compute]
#version 450
// Applies queued snow edits to storage pixels.

// One ordered list per 64x64 tile. One writer per pixel.
// Convention: black (0.0) = full snow, white (1.0) = fully compressed.

layout(local_size_x = 8, local_size_y = 8) in;

layout(r32f, binding = 0) uniform image2D snow_atlas;

const uint OP_MAX_COMPRESS = 0;
const uint OP_ACCUMULATE = 1;

struct Stamp {
	vec2 uv_center;
	vec2 radii; // UV half extents for a circular footprint in metres
	ivec2 pixel_end; // exclusive region limit after rounding up dispatch groups
	float value;
	uint operation;
	ivec2 pixel_start;
	float metres; // radius in metres, zero without physical snow
	float displaced; // share of the removed snow that snow-rim.glsl piles up outside
	float lift; // raises the floor of a stamp that presses, as a share of the full height
	float unused;
};

layout(binding = 1, std430) restrict readonly buffer StampBuffer {
	Stamp stamps[];
};

// Triples of tile coordinates, word offset and count, followed by stamp indices.
layout(binding = 2, std430) restrict readonly buffer BinBuffer { int words[]; };

// One word per pixel, 4096 per bin: removed snow as a half float, then the index of the stamp that pressed it.
layout(binding = 3, std430) restrict writeonly buffer Pressed { uint pressed[]; };

// Decode before max/refill and encode once after all overlapping operations.
// X is the snowfall offset. Y asks for the record of pressed snow.
layout(push_constant) uniform Weather { vec4 offset; } weather;

void main() {
	int header = int(gl_WorkGroupID.z) * 3;
	int key = words[header];
	ivec2 pixel = ivec2(key & 255, key >> 8) * 64 + ivec2(gl_GlobalInvocationID.xy);
	vec2 uv = (vec2(pixel) + 0.5) / vec2(imageSize(snow_atlas));
	int start = words[header + 1];
	int end = start + words[header + 2];
	float result = clamp(imageLoad(snow_atlas, pixel).r - weather.offset.x, 0.0, 1.0);
	bool touched = false;
	float removed = 0.0;
	uint owner = 0xFFFFu;
	for (int i = start; i < end; ++i) {
		Stamp s = stamps[words[i]];
		if (any(lessThan(pixel, s.pixel_start)) || any(greaterThanEqual(pixel, s.pixel_end))) continue;
		vec2 d = (uv - s.uv_center) / s.radii;
		float dist_sq = dot(d, d);
		if (dist_sq >= 1.0) continue;
		float weight = smoothstep(0.0, 1.0, 1.0 - sqrt(dist_sq));
		float value = clamp(s.value * weight, 0.0, 1.0);
		if (s.operation == OP_MAX_COMPRESS) {
			value = min(value - s.lift, 1.0);
			// Snow already lying on the stamp's floor belongs to it unless another stamp just pressed it.
			if (value > result || (value > result - 0.0005 && removed == 0.0)) owner = uint(words[i]);
			removed += max(value - result, 0.0);
			result = max(result, value);
		}
		else if (s.operation == OP_ACCUMULATE) result = max(result - value, 0.0);
		touched = true;
	}
	if (touched) imageStore(snow_atlas, pixel, vec4(result + weather.offset.x));
	if (weather.offset.y > 0.0) {
		uint slot = gl_WorkGroupID.z * 4096u + gl_GlobalInvocationID.y * 64u + gl_GlobalInvocationID.x;
		pressed[slot] = (packHalf2x16(vec2(removed, 0.0)) & 0xFFFFu) | (owner << 16);
	}
}
