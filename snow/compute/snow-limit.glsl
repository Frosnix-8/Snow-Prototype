#[compute]
#version 450
// Keeps the snow at or below the maximum depth that a map painted for some spots.
//
// Runs only over the 64x64 tiles that hold such a spot, after everything that can raise snow there: stamps, settling,
// snowfall and resets. The atlas itself stays inside the limit, so no other shader has to know about it.
// Convention: black (0.0) = full snow, white (1.0) = fully compressed.

layout(local_size_x = 8, local_size_y = 8) in;

layout(r32f, binding = 0) uniform image2D snow_atlas;

// Two words per job: the tile coordinates packed as x | y << 8, then the index of the field in the list below.
layout(binding = 1, std430) restrict readonly buffer Jobs { ivec2 jobs[]; };

struct Field {
	ivec4 pixels; // first pixel and exclusive end of the field in the atlas
	ivec4 grid; // index of the first value, then the number of values along x and y
};
layout(binding = 2, std430) restrict readonly buffer Fields { Field fields[]; };

// The least compression of each spot. The first and last values lie exactly on the border of the field.
layout(binding = 3, std430) restrict readonly buffer Lowest { float lowest[]; };

// X is the snowfall offset, plus a lead while snow is falling.
layout(push_constant) uniform Weather { vec4 offset; } weather;

// The same blend between four values as SnowMap.resample, which the collision uses.
float least_compression(Field field, ivec2 pixel) {
	ivec2 count = field.grid.yz;
	vec2 at = (vec2(pixel - field.pixels.xy) + 0.5) / vec2(field.pixels.zw - field.pixels.xy) * vec2(count - 1);
	ivec2 a = clamp(ivec2(at), ivec2(0), count - 1);
	ivec2 b = min(a + 1, count - 1);
	vec2 part = at - vec2(a);
	int first = field.grid.x;
	float top = mix(lowest[first + a.y * count.x + a.x], lowest[first + a.y * count.x + b.x], part.x);
	float bottom = mix(lowest[first + b.y * count.x + a.x], lowest[first + b.y * count.x + b.x], part.x);
	return mix(top, bottom, part.y);
}

void main() {
	ivec2 job = jobs[gl_WorkGroupID.z];
	ivec2 pixel = ivec2(job.x & 255, (job.x >> 8) & 255) * 64 + ivec2(gl_GlobalInvocationID.xy);
	Field field = fields[job.y];
	if (any(lessThan(pixel, field.pixels.xy)) || any(greaterThanEqual(pixel, field.pixels.zw))) return;
	float least = least_compression(field, pixel);
	// Spots without a limit keep their exact value.
	if (least <= 0.0) return;
	least += weather.offset.x;
	if (imageLoad(snow_atlas, pixel).r < least) imageStore(snow_atlas, pixel, vec4(least));
}
