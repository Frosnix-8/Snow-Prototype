#[compute]
#version 450
// Lets snow slide where it is steeper than it can hold.

// Runs in three passes with barriers between them. Pass 2 comes first and puts tiles to sleep where nothing has moved
// for a while, by removing them from the table. Pass 0 copies the height of every active tile, together with the
// slope each pixel can hold. Pass 1 exchanges snow between pixels one stride apart. Both ends of a pair compute the
// same flow from the same copies, so nothing is lost except the compacted share of the slide.

// One dispatch layer is one 64 x 64 tile of the atlas, in 8 x 8 groups.
layout(local_size_x = 8, local_size_y = 8) in;

// Compression of the snow plus params.offset, from 0 (full) to 1 (bare).
layout(r32f, binding = 0) uniform image2D snow_atlas;
// Two words per tile: coordinates in the low 16 bits with the field index above them, then the step of the last edit.
layout(binding = 1, std430) restrict readonly buffer TileList { int tiles[]; };
// Slot of every atlas tile in the list, or -1.
layout(binding = 2, std430) restrict buffer TileTable { int table[]; };
// Height in the upper 20 bits, strength of the snow in the lower 12.
layout(binding = 3, std430) restrict buffer Copy { uint copies[]; };

// A snow field in the atlas. Snow never slides across its border.
struct Field {
	ivec4 rect; // first pixel and exclusive end
	vec4 scale; // pixels per metre in XY
};
// Fields by the index that a tile carries above its coordinates.
layout(binding = 4, std430) restrict readonly buffer Fields { Field fields[]; };

// Step in which snow last moved, per atlas tile.
layout(binding = 5, std430) restrict buffer Motion { int moved[]; };

// One word per 8x8 group of every slot. Pass 0 sets it where an examined pixel has a drop steep enough to slide, seen
// from either end of the pair. Pass 1 skips all other groups.
layout(binding = 6, std430) restrict buffer Steep { uint steep[]; };
shared uint found;
// Heights of the group, and for every 2x2 block whether its snow might slide and how narrow it is, in thousandths.
shared float heights[64];
shared uint loose[16];
shared uint ridges[16];

// Keep the order and size in sync with SnowComputeManager._settle_snow. Values come from snow_physics_values.gd.
layout(push_constant) uniform Params {
	float offset;
	float stride; // metres
	float mode;
	float full_height; // metres of snow at compression 0
	float stable_slope;
	float narrow_slope;
	float narrow_start;
	float narrow_full;
	float narrow_reach; // metres
	float flow;
	float keep;
	float step;
} params;

// Steps without motion before a tile sleeps, two rounds of all strides. Motion is metres per step.
const int SLEEP_AFTER = 8;
// Metres of change in one step that count as motion. Raising it puts tiles to sleep sooner and can stop slow slides
// early.
const float MOTION = 0.0003;
// Snow slides along eight directions. They turn within their 45 degrees from round to round, or the walls of round
// craters would end up with eight flat sides.
const float TURNS[4] = float[](0.0, 0.3927, 0.19635, 0.58905);
// Directions of the exchange in atlas pixels: along X, along Y and both diagonals.
const ivec2 AXES[4] = ivec2[](ivec2(1, 0), ivec2(0, 1), ivec2(1, 1), ivec2(1, -1));

// Snow height in metres at a pixel.
float height_at(ivec2 p) {
	return (1.0 - clamp(imageLoad(snow_atlas, p).r - params.offset, 0.0, 1.0)) * params.full_height;
}

// True within a rectangle of first pixel and exclusive end.
bool inside(ivec2 p, ivec4 rect) {
	return all(greaterThanEqual(p, rect.xy)) && all(lessThan(p, rect.zw));
}

// Distance between exchanging pixels in this step, in pixels. At least one, so the last stride reaches the neighbours.
vec2 stride_of(Field field) {
	return max(params.stride * field.scale.xy, vec2(1.0));
}

// The eight neighbors of a pixel, one stride away. Opposite ones mirror each other, so both ends of a pair agree.
ivec2 offset_of(int n, vec2 stride) {
	float angle = float(n >> 1) * 0.7853982 + TURNS[(int(params.step) >> 2) & 3];
	// A stride of one pixel still has to reach the diagonal neighbors.
	vec2 direction = vec2(cos(angle), sin(angle));
	if (max(stride.x, stride.y) < 1.5) direction /= max(abs(direction.x), abs(direction.y));
	return ivec2(round(direction * stride)) * ((n & 1) == 0 ? 1 : -1);
}

// Position of the tile of a pixel in the list of this step, or -1 when it is not settling.
int slot_of(ivec2 p) {
	return table[(p.y >> 6) * (imageSize(snow_atlas).x >> 6) + (p.x >> 6)];
}

// Height at a point on a line, or -1 beyond the field, which counts as level ground.
float sample_at(ivec2 p, vec2 along, float k, Field field) {
	ivec2 q = p + ivec2(round(along * k));
	return inside(q, field.rect) ? height_at(q) : -1.0;
}

// Steepest slope down from the crest to the samples on one side of it. The mask picks the samples.
float steepest(vec4 heights, vec4 places, float top, float crest, bvec4 side) {
	vec4 slopes = (top - heights) / max(abs(places - crest), 1.0);
	slopes = mix(vec4(0.0), slopes, side);
	slopes = mix(slopes, vec4(0.0), lessThan(heights, vec4(0.0)));
	return max(max(slopes.x, slopes.y), max(slopes.z, slopes.w));
}

// How narrow the snow at a pixel is along one axis: the gentler of the slopes on both sides of the crest.
// The four points on each side are vectors, because indexing an array with a variable is slow on some GPUs.
float ridge_along(int axis, ivec2 p, float height, Field field) {
	const vec4 AFTER = vec4(1.0, 2.0, 3.0, 4.0);
	vec2 along = vec2(AXES[axis]) * params.narrow_reach;
	float spacing = length(along);
	along *= field.scale.xy;
	vec4 after, before;
	after.x = sample_at(p, along, 1.0, field);
	after.y = sample_at(p, along, 2.0, field);
	after.z = sample_at(p, along, 3.0, field);
	after.w = sample_at(p, along, 4.0, field);
	before.x = sample_at(p, along, -1.0, field);
	before.y = sample_at(p, along, -2.0, field);
	before.z = sample_at(p, along, -3.0, field);
	before.w = sample_at(p, along, -4.0, field);
	float top = height;
	top = max(top, max(max(after.x, after.y), max(after.z, after.w)));
	top = max(top, max(max(before.x, before.y), max(before.z, before.w)));
	// Place of the crest on the line. The nearest one wins a tie.
	float crest = 0.0;
	if (top > height) {
		vec4 a_places = mix(vec4(9.0), AFTER, equal(after, vec4(top)));
		vec4 b_places = mix(vec4(9.0), AFTER, equal(before, vec4(top)));
		float a_near = min(min(a_places.x, a_places.y), min(a_places.z, a_places.w));
		float b_near = min(min(b_places.x, b_places.y), min(b_places.z, b_places.w));
		crest = a_near <= b_near ? a_near : -b_near;
	}
	float own = (top - height) / max(abs(crest), 1.0);
	vec2 slopes = vec2(crest > 0.0 ? own : 0.0, crest < 0.0 ? own : 0.0);
	slopes.x = max(slopes.x, max(steepest(after, AFTER, top, crest, lessThan(AFTER, vec4(crest))),
			steepest(before, -AFTER, top, crest, lessThan(-AFTER, vec4(crest)))));
	slopes.y = max(slopes.y, max(steepest(after, AFTER, top, crest, greaterThan(AFTER, vec4(crest))),
			steepest(before, -AFTER, top, crest, greaterThan(-AFTER, vec4(crest)))));
	return min(slopes.x, slopes.y) / spacing;
}

// True while the tile was edited recently or snow moved in it or beside it.
bool is_awake(ivec2 tile, int last) {
	int side = imageSize(snow_atlas).x >> 6;
	for (int y = max(tile.y - 1, 0); y <= min(tile.y + 1, side - 1); ++y)
		for (int x = max(tile.x - 1, 0); x <= min(tile.x + 1, side - 1); ++x)
			last = max(last, moved[y * side + x]);
	return int(params.step) - last <= SLEEP_AFTER;
}

// Run the pass that params.mode asks for on one pixel. See the top of the file for the order of the passes.
void main() {
	int tile = tiles[gl_WorkGroupID.z * 2u];
	int place = ((tile >> 8) & 255) * (imageSize(snow_atlas).x >> 6) + (tile & 255);
	if (params.mode == 2.0) {
		if (gl_LocalInvocationIndex == 0u && !is_awake(ivec2(tile & 255, (tile >> 8) & 255), tiles[gl_WorkGroupID.z * 2u + 1u]))
			table[place] = -1;
		return;
	}
	if (table[place] < 0) return;
	ivec2 local = ivec2(gl_GlobalInvocationID.xy);
	ivec2 pixel = ivec2(tile & 255, (tile >> 8) & 255) * 64 + local;
	Field field = fields[tile >> 16];
	int index = int(gl_WorkGroupID.z) * 4096 + local.y * 64 + local.x;
	uint group = gl_WorkGroupID.z * 64u + gl_WorkGroupID.y * 8u + gl_WorkGroupID.x;
	if (params.mode == 0.0) {
		// Reading all neighbors of all pixels costs more than everything else together. One pixel per 2x2 block
		// is examined for its block. It takes turns with the other three, once per round of strides.
		// All 64 threads share that work, or most would wait: two neighbors or one axis each, for one of 16 blocks.
		uint thread = gl_LocalInvocationIndex;
		if (thread < 16u) {
			loose[thread] = 0u;
			ridges[thread] = 0u;
		}
		if (thread == 0u) found = 0u;
		float height = height_at(pixel);
		heights[thread] = height;
		barrier();
		int block = int(thread & 15u);
		int part = int(thread >> 4u);
		int turn = (int(params.step) >> 2) & 3;
		ivec2 corner = ivec2(block & 3, block >> 2) * 2 + ivec2(turn & 1, turn >> 1);
		ivec2 examined = pixel - ivec2(gl_LocalInvocationID.xy) + corner;
		float level = heights[corner.y * 8 + corner.x];
		bool valid = inside(examined, field.rect);
		if (valid) {
			vec2 stride = stride_of(field);
			for (int n = part * 2; n < part * 2 + 2; ++n) {
				ivec2 off = offset_of(n, stride);
				if (!inside(examined + off, field.rect)) continue;
				float drop = level - height_at(examined + off);
				if (abs(drop) <= params.narrow_slope * length(vec2(off) / field.scale.xy)) continue;
				atomicOr(found, 1u);
				// Only snow with a steep drop to a neighbor can slide, so only that needs its strength measured.
				if (drop > 0.0) atomicOr(loose[block], 1u);
			}
		}
		barrier();
		if (valid && loose[block] != 0u)
			atomicMax(ridges[block], uint(ridge_along(part, examined, level, field) * 1000.0));
		barrier();
		if (thread == 0u) steep[group] = found;
		// Slope the snow can hold, from 0 (narrow wall) to 1 (broad bank).
		uvec2 own_block = gl_LocalInvocationID.xy >> 1u;
		float ridge = float(ridges[own_block.y * 4u + own_block.x]) / 1000.0;
		float strength = 1.0 - smoothstep(params.narrow_start, params.narrow_full, ridge);
		copies[index] = (uint(height / params.full_height * 1048575.0 + 0.5) << 12) | uint(strength * 4095.0 + 0.5);
		return;
	}
	if (steep[group] == 0u || !inside(pixel, field.rect)) return;
	uint own = copies[index];
	float height = float(own >> 12) / 1048575.0 * params.full_height;
	float own_strength = float(own & 4095u) / 4095.0;
	vec2 stride = stride_of(field);
	float change = 0.0;
	for (int n = 0; n < 8; ++n) {
		ivec2 off = offset_of(n, stride);
		ivec2 other = pixel + off;
		if (!inside(other, field.rect)) continue;
		// Tiles that are not settling act as a wall.
		int slot = slot_of(other);
		if (slot < 0) continue;
		uint data = copies[slot * 4096 + (other.y & 63) * 64 + (other.x & 63)];
		float drop = height - float(data >> 12) / 1048575.0 * params.full_height;
		float strength = drop > 0.0 ? own_strength : float(data & 4095u) / 4095.0;
		float excess = abs(drop) - mix(params.narrow_slope, params.stable_slope, strength) * length(vec2(off) / field.scale.xy);
		if (excess <= 0.0) continue;
		change += (drop > 0.0 ? -1.0 : params.keep) * params.flow * excess;
	}
	if (abs(change) < 0.00001) return;
	if (abs(change) > MOTION) moved[place] = int(params.step);
	float compression = clamp(imageLoad(snow_atlas, pixel).r - params.offset, 0.0, 1.0);
	imageStore(snow_atlas, pixel, vec4(clamp(compression - change / params.full_height, 0.0, 1.0) + params.offset));
}
