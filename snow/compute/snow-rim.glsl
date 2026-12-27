#[compute]
#version 450
// Piles displaced snow up around the area that snow-stamp.glsl just pressed.

// Each pixel outside a stamp looks back along the ray to the stamp's center, adds up what was removed there and
// takes its part of it. The rim profile integrates to one along the ray, so the rim holds the displaced share of
// the removed volume whatever the shape of the pit. Nothing removed means nothing piled up.

// One dispatch layer is one 64 x 64 tile of the atlas, in 8 x 8 groups.
layout(local_size_x = 8, local_size_y = 8) in;

// Compression of the snow plus params.offset, from 0 (full) to 1 (bare).
layout(r32f, binding = 0) uniform image2D snow_atlas;

// Same record as in snow-stamp.glsl.
struct Stamp {
	vec2 uv_center;
	vec2 radii;
	ivec2 pixel_end;
	float value;
	uint operation;
	ivec2 pixel_start;
	float metres;
	float displaced;
	float lift;
	float unused;
};

// Stamps of this frame in the order they were requested.
layout(binding = 1, std430) restrict readonly buffer StampBuffer { Stamp stamps[]; };
// Three words per tile (key, first index, count), then the stamp indices they point to.
layout(binding = 2, std430) restrict readonly buffer BinBuffer { int words[]; };
// What snow-stamp.glsl removed: index of the last stamp in the upper 16 bits (0xFFFF for none), metres as a half float
// below.
layout(binding = 3, std430) restrict readonly buffer Pressed { uint pressed[]; };
// Bin index of every atlas tile, or -1.
layout(binding = 4, std430) restrict readonly buffer TileTable { int table[]; };

// Keep the order and size in sync with SnowComputeManager._apply_pending_stamps. Values come from snow_physics_values.gd.
layout(push_constant) uniform Params {
	float offset;
	float rim_width; // relative to the pressed radius
	float rim_min_width; // metres
	float roughness;
	float rim_max_width; // metres
	float unused_a;
	float unused_b;
	float unused_c;
} params;

// Width of the rim in metres for a pressed radius in metres. Same rule as rim_width_around in snow_physics_values.gd.
float rim_width(float radius) {
	return clamp(params.rim_width * radius, params.rim_min_width, params.rim_max_width);
}

// Samples along a ray through a stamp. More give a smoother rim and cost more.
const int SAMPLES = 24;
// Times the search for the edge halves the gap between two samples.
const int EDGE_STEPS = 4;
// Index in the pressed buffer that stands for no stamp.
const uint NOT_PRESSED = 0xFFFFu;

// Record of the pressed buffer at a pixel. Pixels off the atlas or in tiles without a stamp count as not pressed.
uint pressed_at(ivec2 pixel) {
	ivec2 size = imageSize(snow_atlas);
	if (any(lessThan(pixel, ivec2(0))) || any(greaterThanEqual(pixel, size))) return NOT_PRESSED << 16;
	int slot = table[(pixel.y >> 6) * (size.x >> 6) + (pixel.x >> 6)];
	if (slot < 0) return NOT_PRESSED << 16;
	return pressed[slot * 4096 + (pixel.y & 63) * 64 + (pixel.x & 63)];
}

// Pseudorandom value from 0 to 1 for a point.
float hash(vec2 p) {
	vec3 q = fract(vec3(p.xyx) * 0.1031);
	q += dot(q, q.yzx + 33.33);
	return fract((q.x + q.y) * q.z);
}

// Smooth noise from -1 to 1 with one feature per unit.
float noise(vec2 p) {
	vec2 cell = floor(p);
	vec2 f = smoothstep(0.0, 1.0, p - cell);
	return mix(mix(hash(cell), hash(cell + vec2(1, 0)), f.x),
			mix(hash(cell + vec2(0, 1)), hash(cell + vec2(1, 1)), f.x), f.y) * 2.0 - 1.0;
}

// Crumbs of a frequency per metre, fading out where the atlas has too few pixels to draw them.
float crumbs(vec2 place, float frequency, float pixels_per_metre) {
	return noise(place * frequency) * smoothstep(1.0, 5.0, pixels_per_metre / frequency);
}

// ============ MAIN: rim of one stamp ============

// Snow that one stamp removed along the ray through this pixel, in cubic metres per radian. edge returns the share of
// the ray where the stamp last touched the surface.
float removed_volume(uint index, vec2 center, vec2 ray, float metres, out float edge) {
	float volume = 0.0;
	edge = 0.0;
	for (int k = 0; k < SAMPLES; ++k) {
		float t = (float(k) + 0.5) / float(SAMPLES);
		uint data = pressed_at(ivec2(floor(center + ray * t)));
		if ((data >> 16) != index) continue;
		edge = t;
		volume += unpackHalf2x16(data & 0xFFFFu).x * t;
	}
	return volume * (metres * metres / float(SAMPLES));
}

// Find the edge more precisely than the samples do, or the rim would show their spacing as steps.
float refine_edge(uint index, vec2 center, vec2 ray, float edge) {
	float outside = edge + 1.0 / float(SAMPLES);
	for (int k = 0; k < EDGE_STEPS; ++k) {
		float middle = 0.5 * (edge + outside);
		if ((pressed_at(ivec2(floor(center + ray * middle))) >> 16) == index) edge = middle;
		else outside = middle;
	}
	return edge;
}

// Height in metres of a rim that holds this volume, at a distance from the center. edge is where the rim starts, also
// in metres.
float rim_height(float volume, float edge, float distance_to_center) {
	float width = rim_width(edge);
	float t = (distance_to_center - edge) / width;
	if (t <= 0.0 || t >= 1.0) return 0.0;
	// t(1-t)^2 rises quickly and trails off. Its integrals over 1 and t are 1/12 and 1/30.
	return volume * t * (1.0 - t) * (1.0 - t) / (width * (edge / 12.0 + width / 30.0));
}

// Height in metres that one stamp piles up at a pixel. pressed_by is the last stamp that pressed the pixel itself.
float stamp_deposit(uint index, ivec2 pixel, vec2 size, uint pressed_by) {
	Stamp s = stamps[index];
	if (s.displaced <= 0.0) return 0.0;
	if (any(lessThan(pixel, s.pixel_start)) || any(greaterThanEqual(pixel, s.pixel_end))) return 0.0;
	// Snow landing under this or a later stamp is squashed right away.
	if (pressed_by != NOT_PRESSED && pressed_by >= index) return 0.0;
	vec2 d = ((vec2(pixel) + 0.5) / size - s.uv_center) / s.radii;
	float dist = length(d);
	float distance_to_center = dist * s.metres;
	if (dist < 0.001 || distance_to_center >= s.metres + rim_width(s.metres)) return 0.0;
	vec2 center = s.uv_center * size;
	vec2 ray = d / dist * s.radii * size;
	float edge;
	float volume = removed_volume(index, center, ray, s.metres, edge);
	if (volume <= 0.0) return 0.0;
	edge = refine_edge(index, center, ray, edge) * s.metres;
	return s.displaced * rim_height(volume, edge, distance_to_center);
}

// Atlas pixels per metre, taken from the stamps of this tile.
vec2 atlas_density(int start, int end, vec2 size) {
	vec2 density = vec2(1.0);
	for (int i = start; i < end; ++i) {
		Stamp s = stamps[words[i]];
		if (s.metres > 0.0) density = s.radii * size / s.metres;
	}
	return density;
}

// Factor around 1 that breaks a smooth rim into crumbs. Its mean is 1, so the volume stays the same.
float crumble(ivec2 pixel, vec2 pixels_per_metre) {
	vec2 place = vec2(pixel) / pixels_per_metre;
	return 1.0 + params.roughness * (0.6 * crumbs(place, 7.0, pixels_per_metre.x) + 0.4 * crumbs(place, 16.0, pixels_per_metre.x));
}

// Add up what every stamp of this tile piled up on this pixel, then raise the snow by it.
void main() {
	int bin = int(gl_WorkGroupID.z) * 3;
	int key = words[bin];
	int start = words[bin + 1];
	int end = start + words[bin + 2];
	ivec2 pixel = ivec2(key & 255, key >> 8) * 64 + ivec2(gl_GlobalInvocationID.xy);
	vec2 size = vec2(imageSize(snow_atlas));
	uint pressed_by = pressed_at(pixel) >> 16;
	float deposit = 0.0;
	for (int i = start; i < end; ++i) {
		deposit += stamp_deposit(uint(words[i]), pixel, size, pressed_by);
	}
	if (deposit <= 0.0) return;
	deposit *= crumble(pixel, atlas_density(start, end, size));
	float compression = clamp(imageLoad(snow_atlas, pixel).r - params.offset, 0.0, 1.0);
	imageStore(snow_atlas, pixel, vec4(max(compression - deposit, 0.0) + params.offset));
}
