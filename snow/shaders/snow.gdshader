// Displaces snow vertices and shades surface detail, ice and crystals.
// Texture values encode compression. Invert them before converting to height in metres.
shader_type spatial;
render_mode depth_draw_opaque, diffuse_lambert_wrap, specular_schlick_ggx; 

// Smallest cosine between the snow slope and the view that fragment() fades its glow with.
const float SMALLEST_FACING = 0.001;

// Snow that fell since the last rebase, as a share of max_height. Atlas values include it. Only SnowComputeManager sets
// it.
global uniform float snowfall_offset;
// Slopes written beside mip one. Only the classic surface reads them, see SnowComputeManager.require_slopes.
uniform sampler2D cached_slopes : filter_linear, repeat_disable;
// Displayed atlas with its mips: 0 is full snow and 1 is bare ground, plus snowfall_offset.
uniform sampler2D snow_tex : filter_linear_mipmap_anisotropic, repeat_disable;
// Not used. Kept because saved materials still assign it.
uniform sampler2D snow_curve_intensity;
//height of the snow when at max height.
uniform float max_height : hint_range(0.0, 2.0, 0.1) = 2.0;
// Editor lightmap geometry already includes its height and has no gameplay atlas.
instance uniform float preview_compression = -1.0;
// Light added for fields without a lightmap, as a share of the surface colour. Higher values brighten the shaded side.
instance uniform float baked_ambient_fill : hint_range(0.0, 1.0) = 0.0;
// Leaf center in body-local X/Z metres. Legacy meshes keep their own transforms.
instance uniform vec2 patch_center = vec2(0.0);
// Leaf footprint in local metres for matching coarse edge distances.
instance uniform vec2 leaf_size = vec2(0.0);
// Atlas UV origin and extent of this mesh. Zero extent selects legacy tile_scale.
instance uniform vec2 patch_extent = vec2(0.0);
// Complete surface bounds (min UV, max UV), shared by every quadtree leaf.
instance uniform vec4 surface_bounds = vec4(0.0, 0.0, 1.0, 1.0);
// Pin only the exterior vertex ring to compression 1, never internal LOD edges.
instance uniform bool snap_border = false;
// Radius of the four corners in metres. Zero leaves the field a rectangle.
instance uniform float corner_radius = 0.0;
// Fine intervals per neighbouring segment on the left, right, top and bottom.
instance uniform vec4 edge_strides = vec4(1.0);
// Number of intervals along a leaf edge, used to locate matching coarse vertices.
instance uniform vec2 patch_segments = vec2(64.0);
// Zero disables morphing on snippets, legacy surfaces and opted-out fields.
instance uniform float morph_levels = 0.0;
// Growth of the collapse distance from one ring to the next. UnifiedSnow sets it.
uniform float regular_step = 2.0;
// Legacy root distance, or this patch’s collapse end in metres for negative morph_levels.
instance uniform float root_distance = 1.0;
// Detail repeats per atlas UV unit, zero selects the original tile mapping.
instance uniform vec2 detail_repeats = vec2(0.0);
// Corner of this mesh in the atlas, in UV.
instance uniform vec2 UV_local_coordinates = vec2(0.0,0.0);
// Zero is the finest ring of the tree and -1 the finer ring around the camera.
instance uniform int lod_level : hint_range(-1, 6, 1) = 0;
// = 128 / 2048
uniform float tile_scale = 0.0625 ;
// Light the shape of the snow. Off keeps the flat normal of the mesh, for comparison.
uniform bool update_normal_on_vertex_displace = true;


group_uniforms normal_blur;
// Half width in texels over which the classic surface measures its slope. Higher values give softer, rounder marks.
uniform float normal_blur_radius : hint_range(1.0, 6.0, 0.1) = 2.0;
// Samples of the vertex blur: 2 * quality + 1 per axis. Higher values are smoother and cost more.
uniform int blur_quality : hint_range(1, 4, 1) = 2;
// Measure slopes at the vertices instead of the pixels. Cheaper, but blurry where the mesh is coarse. Classic surface
// only.
uniform bool use_vertex_normals = false;
group_uniforms detail;
// Repeating normal map of the fine snow texture. Only red and green are read.
uniform sampler2D detail_normal_tex : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
// Repeating colour of the fine snow texture.
uniform sampler2D detail_albedo_tex : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
// Repeats of both detail textures. Higher values give finer detail that repeats more visibly.
uniform float detail_scale : hint_range(0.1, 32.0, 0.1) = 8.0;
// Depth of the fine detail in the lighting. 0 leaves the snow smooth, higher values make it rougher.
uniform float detail_normal_strength : hint_range(0.0, 2.0, 0.05) = 0.5;
// Contrast of the fine detail in the colour. 0 removes it.
uniform float detail_albedo_strength : hint_range(0.0, 1.0, 0.05) = 0.3;
// Darkens surfaces that face the ground, which only tilted detail does. Higher values darken more, 0 turns it off.
uniform float detail_downward_darkening : hint_range(0.0, 5.0, 0.1) = 0.2;
// ---- Rim: how snow looks where the view grazes it. The defaults are the look of the day. ----
group_uniforms rim;
// Share of white mixed into the snow color at the most grazing angle.
uniform float rim_whiteness : hint_range(0.0, 1.0, 0.01) = 0.5;
// Extra light reflected there: 1 doubles it. Dark snow stays dark.
uniform float rim_strength : hint_range(0.0, 4.0, 0.05) = 0.0;
// Share of white mixed into all snow, at any angle.
uniform float snow_whiteness : hint_range(0.0, 1.0, 0.01) = 0.0;
group_uniforms crystals;
// Sparkle of pressed snow. Lower values give fewer, weaker crystals and less of the smoother sheen of pressed snow.
uniform float crystal_strength : hint_range(0.0, 1.0) = 1.0;
group_uniforms fresh_snow;
// Roughness of even snow, for a soft sheen. 1 turns the sheen off. Uneven snow is always at 1.
uniform float fresh_roughness : hint_range(0.4, 1.0, 0.01) = 0.72;
// Icy sheen of untouched snow at flat viewing angles. Raising it makes the highlight brighter, and above COAT_NARROWEST
// also wider: 0.4 is subtle, 0.8 is strong, and 0 turns it off. The game sets it through SnowSurfaceManager.fresh_coat.
// See fresh_snow_coat.
uniform float fresh_coat : hint_range(0.0, 1.0, 0.01) = 0.0;
group_uniforms broken_snow;
// Fine grain on steep walls and broken edges near the camera. Raising it makes them look rougher and a little darker,
// lowering it smoother, and 0 turns it off. See broken_snow_grain.
uniform float broken_grain : hint_range(0.0, 1.0, 0.05) = 1.0;
group_uniforms stylized_ice;
// Colour of deep, untouched snow.
uniform vec3 ice_deep_color : source_color = vec3(0.05, 0.25, 0.65);
// Colour of thin, pressed snow.
uniform vec3 ice_shallow_color : source_color = vec3(0.85, 0.95, 1.0);
// How early snow takes the shallow colour while it is pressed. Higher values change it sooner.
uniform float ice_tint_power : hint_range(0.5, 4.0, 0.1) = 1.5;
// Colour of the light that seems to come from inside the snow.
uniform vec3 ice_glow_color : source_color = vec3(0.4, 0.75, 1.0);
// Not used. Kept because saved materials still assign it.
uniform float minimum_glow_strength : hint_range(0.0, 1.0, 0.001) = 0.2;
// Brightness of the glow. 0 turns it off.
uniform float ice_glow_strength : hint_range(0.0, 3.0, 0.001) = 1.0;
// How quickly the glow fades below the height of the snow around. Higher values make marks darker. 4 has a cheaper
// path.
uniform float glow_contrast : hint_range(1.0, 8.0, 0.1) = 4.0;
// Share of the glow lost where the surface faces the camera. 0 keeps all of it.
uniform float emission_reduction_intensity : hint_range(0.0, 1.0, 0.01) = 0.2;
// How narrow that loss is. Higher values limit it to surfaces seen straight on.
uniform float emission_reduction_sharpness : hint_range(0.1, 12.0, 0.1) = 3.0;
// Snow thinner than this share of max_height glows less, down to none on bare ground.
uniform float glow_min_depth : hint_range(0.0, 0.3, 0.01) = 0.05;
// Atlas mip that gives the height of the snow around. Higher values compare with a wider area. 6 has a cheaper path.
uniform float glow_average_mip : hint_range(0.0, 6.0, 1.0) = 4.0;
group_uniforms prototype;
// Local shader experiments. All switches default to the shipped paths.
uniform bool prototype_fast_clamp = false;
// Fade crystals between 8 and 16 metres from the camera.
uniform bool fade_distant_crystals = false;
// Skip the coarse grid where a vertex is too close to blend yet. Same picture.
uniform bool prototype_fast_morph = false;
// Take slopes from 4 samples instead of 8. Cheaper, but diagonal edges look rougher.
uniform bool prototype_four_tap_normal = false;
// Bilinear cross-axis smoothing of the four pairs in a Sobel-like stencil.
uniform bool prototype_box_gradient = false;
// Reconstruct atlas slopes at grid vertices and interpolate across triangles.
uniform bool prototype_smooth_vertex_normal = false;
// Take slopes from a coarser mip at a distance, to calm shimmer.
uniform bool prototype_filtered_slope = false;
// Read the average height with 1 sample instead of 4. reduced_detail of SnowSurface turns it on.
uniform bool prototype_single_tap_averages = false;
// Take the vertex normals of the classic surface from cached_slopes.
uniform bool use_cached_slopes = false;
// Fade crystals and the valley glow once they are smaller than a pixel, and skip their averages there.
// Optimized fields turn it on.
uniform bool fade_by_pixel_size = false;
group_uniforms debug;
// Pass half the glow through the lighting, so that it dims in the dark. Off emits all of it.
uniform bool light_driven_ice_glow = false;
group_uniforms;

// Direction the snow rises in, in local space. The same for the whole mesh.
varying flat vec3 displacement_up;

// Rebuild a smooth surface at the density of the mesh and of the screen. Off keeps the plain bilinear heights
// with their separate normals. UnifiedSnow sets it from SnowSurface.surface_detail.
uniform bool smooth_surface = false;
#include "res://addons/dynamic-interactible-snow/snow/shaders/snow_surface.gdshaderinc"
#include "res://addons/dynamic-interactible-snow/snow/shaders/snow_outline.gdshaderinc"


// Zero means the surface needs dynamic clamping (legacy or small atlas region).
uniform vec4 atlas_bounds_0 = vec4(0.0);
// The same for mip 3, which the relief reads.
uniform vec4 atlas_bounds_3 = vec4(0.0);
// The same for mip 6, which the glow reads.
uniform vec4 atlas_bounds_6 = vec4(0.0);

// Limit the filter footprint to the reserved rectangle at each sampled mip.
float stored_depth(vec2 uv, float mip) {
	if (preview_compression >= 0.0) {
		return preview_compression;
	}
	if (patch_extent.x == 0.0) {
		return textureLod(snow_tex, uv, mip).r;
	}
	vec2 texels = vec2(textureSize(snow_tex, 0));
	if (mip == 0.0 && atlas_bounds_0.z > 0.0) {
		return textureLod(snow_tex, clamp(uv, atlas_bounds_0.xy, atlas_bounds_0.zw), 0.0).r;
	}
	if (mip == 3.0 && atlas_bounds_3.z > 0.0) {
		return textureLod(snow_tex, clamp(uv, atlas_bounds_3.xy, atlas_bounds_3.zw), 3.0).r;
	}
	if (mip == 6.0 && atlas_bounds_6.z > 0.0) {
		return textureLod(snow_tex, clamp(uv, atlas_bounds_6.xy, atlas_bounds_6.zw), 6.0).r;
	}
	if (prototype_fast_clamp && mip == 0.0) {
		vec2 lo = (ceil(surface_bounds.xy * texels) + 0.5) / texels;
		vec2 hi = (floor(surface_bounds.zw * texels) - 0.5) / texels;
		return textureLod(snow_tex, clamp(uv, lo, hi), 0.0).r;
	}
	vec2 span = (surface_bounds.zw - surface_bounds.xy) * texels;
	float level = min(floor(mip), floor(log2(min(span.x, span.y))));
	vec2 step_uv = vec2(exp2(level)) / texels;
	vec2 lo = (ceil(surface_bounds.xy / step_uv) + 0.5) * step_uv;
	vec2 hi = (floor(surface_bounds.zw / step_uv) - 0.5) * step_uv;
	if (any(greaterThan(lo, hi))) {
		lo = surface_bounds.xy + 0.5 / texels;
		hi = surface_bounds.zw - 0.5 / texels;
		level = 0.0;
	}
	return textureLod(snow_tex, clamp(uv, lo, hi), level).r;
}

// Compression at a UV without the snowfall offset: 0 is full snow and 1 is bare ground.
float snow_depth(vec2 uv, float mip) {
	float stored = stored_depth(uv, mip);
	return preview_compression >= 0.0 ? stored : clamp(stored - snowfall_offset, 0.0, 1.0);
}

// Snow height in metres at full resolution, with bilinear filtering.
float sample_snow_height(vec2 uv) {
	return (1.0 - clamp(snow_depth(uv, 0.0), 0.0, 1.0)) * max_height;
}

// Optional vertex mode filters heights before taking differences.
float sample_snow_height_smooth(vec2 uv, float texel_size) {
	float height = 0.0;
	float total_weight = 0.0;
	float radius = max(normal_blur_radius, 0.001);
	for (int y = -blur_quality; y <= blur_quality; y++) {
		for (int x = -blur_quality; x <= blur_quality; x++) {
			vec2 offset = vec2(float(x), float(y));
			float weight = exp(-dot(offset, offset) / (2.0 * radius * radius));
			height += sample_snow_height(uv + offset * texel_size) * weight;
			total_weight += weight;
		}
	}
	return height / total_weight;
}

// Estimate rise per metre from central differences.
vec2 snow_height_gradient(vec2 uv, float texel_size, vec2 metres_per_uv) {
	vec2 step_x = vec2(texel_size, 0.0);
	vec2 step_y = vec2(0.0, texel_size);
	float rise_x = sample_snow_height_smooth(uv + step_x, texel_size) -
		sample_snow_height_smooth(uv - step_x, texel_size);
	float rise_y = sample_snow_height_smooth(uv + step_y, texel_size) -
		sample_snow_height_smooth(uv - step_y, texel_size);
	return vec2(rise_x, rise_y) / (2.0 * texel_size * metres_per_uv);
}

// Snow height in metres at a mip, for the slopes of the classic surface.
float slope_height(vec2 uv, float mip) {
	return (1.0 - clamp(snow_depth(uv, mip), 0.0, 1.0)) * max_height;
}

// Symmetric four-tap box gradient with smoothing perpendicular to each slope.
vec2 box_snow_gradient(vec2 uv, vec2 step_uv, vec2 metres_per_uv, float mip) {
	// Four corners of a box. Each tap contributes to both axis differences.
	// Unlike Sobel, this equally weights the two rows and omits the middle row.
	vec2 half_step = step_uv * 0.5;
	float nw = slope_height(uv - half_step, mip);
	float ne = slope_height(uv + vec2(half_step.x, -half_step.y), mip);
	float sw = slope_height(uv + vec2(-half_step.x, half_step.y), mip);
	float se = slope_height(uv + half_step, mip);
	return vec2((ne - nw) + (se - sw), (sw - nw) + (se - ne)) /
		(2.0 * step_uv * metres_per_uv);
}

// Slope of the classic surface at a pixel, as rise per metre along local X and Z.
// A Sobel gradient in atlas space: each axis averages three parallel differences with weights 1:2:1 and shares the
// corners.
vec2 fragment_height_gradient(vec2 uv) {
	vec2 texels = vec2(textureSize(snow_tex, 0));
	vec2 metres_per_uv = patch_extent.x > 0.0 ? leaf_size / patch_extent : vec2(6.0 / tile_scale);
	float mip = 0.0;
	if (prototype_filtered_slope) {
		vec2 dx_texels = dFdx(uv) * texels;
		vec2 dy_texels = dFdy(uv) * texels;
		float footprint = max(length(dx_texels), length(dy_texels));
		mip = clamp(floor(log2(max(footprint, 1.0))), 0.0, 4.0);
	}
	vec2 step_uv = normal_blur_radius * exp2(mip) / texels;
	if (prototype_box_gradient) {
		return box_snow_gradient(uv, 2.0 * step_uv, metres_per_uv, mip);
	}
	vec2 dx = vec2(step_uv.x, 0.0);
	vec2 dz = vec2(0.0, step_uv.y);
	vec2 axial = vec2(
		slope_height(uv + dx, mip) - slope_height(uv - dx, mip),
		slope_height(uv + dz, mip) - slope_height(uv - dz, mip)
	);
	if (prototype_four_tap_normal) {
		return axial / (2.0 * step_uv * metres_per_uv);
	}
	float diagonal = slope_height(uv + dx + dz, mip) - slope_height(uv - dx - dz, mip);
	float opposite = slope_height(uv + dx - dz, mip) - slope_height(uv - dx + dz, mip);
	vec2 corners = vec2(diagonal + opposite, diagonal - opposite);
	return (2.0 * axial + corners) / (8.0 * step_uv * metres_per_uv);
}

// Average nearby height samples.
float sample_average_snow_height(vec2 uv, float mip) {
	if (preview_compression >= 0.0) {
		return sample_snow_height(uv);
	}
	if (prototype_single_tap_averages) {
		return (1.0 - snow_depth(uv, mip)) * max_height;
	}
	float texel = 1.0 / float(textureSize(snow_tex, 0).x);
	float h = 0.0;

	h += snow_depth(uv + texel * vec2( 4.0,  0.0), mip);
	h += snow_depth(uv + texel * vec2(-4.0,  0.0), mip);
	h += snow_depth(uv + texel * vec2( 0.0,  4.0), mip);
	h += snow_depth(uv + texel * vec2( 0.0, -4.0), mip);

	return (1.0 - h * 0.25) * max_height;
}
// Returns local snow height relative to the average snow height.
// If local snow is higher than the regional average, it is treated as 100%.
// This prevents large-scale compression from killing the glow.
float sample_relative_snow_height(vec2 uv, float mip_level) {
	float local_height = sample_snow_height(uv);
	float average_height = sample_average_snow_height(uv, mip_level);

	return clamp(
		local_height / max(average_height, 0.0001),
		0.0,
		1.0
	);
}

// Distance from the edge of the surface, in atlas UV, that still counts as on it. It only covers rounding errors.
const float BORDER_TOLERANCE = 0.0000001;

// Whether a vertex belongs to the exterior ring that snap_border pins to the ground. Both vertex heights ask this, so
// that every surface ends at the same place.
bool on_pinned_border(vec2 uv) {
	vec2 edge = min(uv - surface_bounds.xy, surface_bounds.zw - uv);
	return snap_border && min(edge.x, edge.y) <= BORDER_TOLERANCE;
}

// Height of a vertex in metres. Pinned corners must contribute zero to both ends of a stitched segment.
float vertex_height(vec2 uv) {
	return on_pinned_border(uv) ? 0.0 : sample_snow_height(uv);
}

// The same on the rebuilt surface, at an atlas mip.
float smooth_vertex_height(vec2 uv, float mip) {
	return on_pinned_border(uv) ? 0.0 : (1.0 - smooth_snow(uv, mip).z) * max_height;
}

// Height of the rebuilt surface for a vertex at xz, in local metres. The mip follows the distance to the camera.
float smooth_mesh_height(vec2 uv, vec2 xz, vec3 camera_local) {
	float spacing = spacing_mip(vec3(xz.x, max_height * 0.5, xz.y) - camera_local);
	// The smoothing covers one more mip than it samples.
	return smooth_vertex_height(uv, clamp(spacing - 1.0, 0.0, LAST_HEIGHT_MIP));
}

// Reconstruct the triangle of a coarser PlaneMesh. Godot splits each cell
// between (1,0) and (0,1). Sampling that diagonal also preserves pinned edges.
float grid_height(vec2 uv, float level) {
	vec2 step_uv = (surface_bounds.zw - surface_bounds.xy) /
		(patch_segments * exp2(morph_levels - level));
	vec2 cell = (uv - surface_bounds.xy) / step_uv;
	vec2 corner = surface_bounds.xy + floor(cell) * step_uv;
	vec2 f = fract(cell);
	if (f.x + f.y > 1.0) {
		corner += step_uv;
		step_uv = -step_uv;
		f = vec2(1.0) - f;
	}
	return (1.0 - f.x - f.y) * vertex_height(corner)
		+ f.x * vertex_height(corner + vec2(step_uv.x, 0.0))
		+ f.y * vertex_height(corner + vec2(0.0, step_uv.y));
}

// All leaves use the same camera and distance function, including shadow passes.
// Blend in the last quarter of each split radius. A stitched edge uses
// the minimum LOD of its coarser neighbour.
float morph_height(vec2 uv, vec3 offset_m, float minimum_lod) {
	if (morph_levels == 0.0 || minimum_lod >= morph_levels) {
		return vertex_height(uv);
	}
	float distance_m = length(offset_m);
	float ratio = distance_m / root_distance;
	if (prototype_fast_morph && ratio < 0.75 * exp2(minimum_lod + 1.0 - morph_levels)) {
		return vertex_height(uv);
	}
	float level = clamp(floor(log2(max(ratio, 0.00001))) + morph_levels, minimum_lod, morph_levels);
	float base = level == minimum_lod ? vertex_height(uv) : grid_height(uv, level);
	if (level == morph_levels) {
		return base;
	}
	float weight = smoothstep(0.75, 1.0, ratio * exp2(morph_levels - level - 1.0));
	if (weight == 0.0) {
		return base;
	}
	return mix(base, grid_height(uv, level + 1.0), weight);
}

// Rings a vertex can collapse through.
const int MORPH_STEPS = 6;
// Where a ring starts to collapse, as the square of its share of the collapse distance: 0.49 is 70 %.
const float RING_START = 0.49;
// Where the finer ring around the camera ends, as the square of the same distance. It equals RING_START, so that this
// ring is gone where the next one starts to collapse. Keep it that way, or gaps open between them.
const float NEAR_RING_END = RING_START;
// Where the finer ring starts to collapse, as the square of its share of its own end. Raising it keeps the finest mesh
// farther out but makes the change more sudden.
const float NEAR_RING_START = 0.72;

// Each completed step maps a 2x2 group onto the parent lattice. Re-evaluate
// distance at the surviving point so stitched neighbours agree at every level.
// UV, displacement, normals and detail coordinates all follow that same point.
vec2 regular_morph_uv(vec2 uv, vec3 camera_local) {
	vec2 grid = round(uv * patch_segments);
	float end_m = root_distance;
	for (int i = 0; i < MORPH_STEPS; i++) {
		if (float(lod_level + i) >= -morph_levels) { break; }
		vec2 xz = patch_center + (grid / patch_segments - 0.5) * leaf_size;
		vec3 delta = vec3(xz.x, max_height * 0.5, xz.y) - camera_local;
		// The near ring blends in a narrower band that ends where the first ring starts to blend.
		bool near = lod_level + i < 0;
		float t = dot(delta, delta) / (end_m * end_m * (near ? NEAR_RING_END : 1.0));
		float start = near ? NEAR_RING_START : RING_START;
		if (t <= start) { break; }
		float stride = exp2(float(i + 1));
		vec2 parent = floor(grid / stride) * stride;
		grid = mix(grid, parent, smoothstep(start, 1.0, t));
		if (t < 1.0) { break; }
		if (!near) { end_m *= regular_step; }
	}
	return grid / patch_segments;
}

// Displace the mesh and stitch borders using separate X and Z patch_segments.
void vertex() {
	// Collapse intermediate boundary vertices onto the coarse grid. This
	// avoids T-junctions even when an edge spans only a few screen pixels.
	mat4 world_to_local = inverse(MODEL_MATRIX);
	float minimum_lod = float(lod_level);
	if (leaf_size.x > 0.0) {
		vec2 grid = round(UV * patch_segments);
		float sx = grid.y == 0.0 ? edge_strides.z : (grid.y == patch_segments.y ? edge_strides.w : 1.0);
		float sy = grid.x == 0.0 ? edge_strides.x : (grid.x == patch_segments.x ? edge_strides.y : 1.0);
		vec2 stride = vec2(sx, sy);
		if (edge_strides.x < 0.0) {
			// Negative values encode the common boundary interval count.
			// Round to the same lattice even for different interior grid sizes.
			vec2 counts = max(-stride, vec2(1.0));
			vec2 snapped = round((grid / patch_segments) * counts) / counts;
			UV = mix(grid / patch_segments, snapped, lessThan(stride, vec2(0.0)));
		} else {
			UV = floor(grid / stride) * stride / patch_segments;
		}
		if (morph_levels < 0.0) {
			UV = regular_morph_uv(UV, (world_to_local * MAIN_CAM_INV_VIEW_MATRIX[3]).xyz);
		}
		UV2 = UV;
		VERTEX.xz = (UV - vec2(0.5)) * leaf_size;
		if (morph_levels > 0.0) {
			minimum_lod += log2(max(sx, sy));
		}
	}
	VERTEX.xz += patch_center;
	float outline_share = 1.0;
	if (corner_radius > 0.0) {
		// Vertices in a cut corner move onto its arc. Texture coordinates follow, so nothing is stretched.
		vec2 metres = (surface_bounds.zw - surface_bounds.xy) / patch_extent * leaf_size;
		vec2 place = snow_inside_outline(VERTEX.xz, metres, corner_radius);
		UV += (place - VERTEX.xz) / leaf_size;
		UV2 = UV;
		VERTEX.xz = place;
		outline_share = snow_outline_share(place, metres, corner_radius);
	}
	vec2 UV_local = (UV * (patch_extent.x > 0.0 ? patch_extent : vec2(tile_scale))) + UV_local_coordinates;
	vec3 local_up = normalize(world_to_local[1].xyz);
	displacement_up = local_up;

	if (preview_compression < 0.0) {
		float final_height;
		if (smooth_surface) {
			final_height = smooth_mesh_height(UV_local, VERTEX.xz, (world_to_local * MAIN_CAM_INV_VIEW_MATRIX[3]).xyz);
		} else if (morph_levels == 0.0 || minimum_lod >= morph_levels) {
			final_height = vertex_height(UV_local);
		} else {
			vec3 offset_m = VERTEX - (world_to_local * MAIN_CAM_INV_VIEW_MATRIX[3]).xyz;
			final_height = morph_height(UV_local, offset_m, minimum_lod);
		}
		VERTEX += local_up * final_height * outline_share;
	}

	if (preview_compression < 0.0 && !smooth_surface && (use_vertex_normals || prototype_smooth_vertex_normal) && update_normal_on_vertex_displace) {
		float texel_size = 1.0 / float(textureSize(snow_tex, 0).x);
		vec2 metres_per_uv = patch_extent.x > 0.0 ? leaf_size / patch_extent : vec2(6.0 / tile_scale);
		// A shared atlas-space radius keeps equal positions equal across patch LODs.
		vec2 step_uv = 2.0 * normal_blur_radius / vec2(textureSize(snow_tex, 0));
		vec2 slope;
		if (use_cached_slopes) {
			// Invert compression into height. Avoid sampling adjacent atlas allocations.
			vec2 pad = 0.5 / vec2(textureSize(snow_tex, 0));
			vec2 coord = clamp(UV_local, atlas_bounds_0.xy + pad, atlas_bounds_0.zw - pad);
			slope = -textureLod(cached_slopes, coord, 0.0).rg * max_height * vec2(textureSize(snow_tex, 0)) / metres_per_uv;
		} else {
			slope = prototype_smooth_vertex_normal
				? box_snow_gradient(UV_local, step_uv, metres_per_uv, 0.0)
				: snow_height_gradient(UV_local, texel_size, metres_per_uv);
		}
		vec3 slope_x = vec3(1.0, 0.0, 0.0) + local_up * slope.x;
		vec3 slope_z = vec3(0.0, 0.0, 1.0) + local_up * slope.y;
		float handedness = sign(dot(cross(NORMAL, TANGENT), BINORMAL));
		NORMAL = normalize(cross(slope_z, slope_x));
		TANGENT = normalize(slope_x * sign(TANGENT.x));
		BINORMAL = normalize(cross(NORMAL, TANGENT)) * handedness;
	}
}

// Rebuilt surface at a pixel. X and Y hold the slope as rise per metre along local X and Z, Z the compression from 0
// to 1. Call it outside of branches that differ between pixels, because it takes derivatives.
vec3 smooth_pixel(vec2 uv) {
	vec3 surface = smooth_snow(uv, pixel_mip(uv));
	return vec3(surface.xy * (patch_extent / leaf_size), surface.z);
}

// ============ MAIN: roughness of the snow ============
// Cosine of the slope below which snow counts as a wall, about 37 degrees. Raising it makes gentler slopes matte.
const float WALL_UPRIGHT = 0.80;
// Cosine above which it counts as level, about 16 degrees.
const float LEVEL_UPRIGHT = 0.96;
// Metres above the snow around it, as a negative number, at which an edge is fully broken.
const float BROKEN_EDGE = -0.10;
// The same where an edge starts to look broken. Closer to 0 also makes small bumps matte.
const float EVEN_EDGE = -0.03;
// Metres below the snow around it at which snow starts to count as pressed.
const float PRESSED_START = 0.015;
// Metres at which it is fully pressed. Raising it leaves shallow tracks with fewer crystals.
const float PRESSED_FULL = 0.10;
// Roughness of uneven snow. 1 is matte.
const float UNEVEN_ROUGHNESS = 1.0;
// Roughness of pressed, level snow. Lowering it makes tracks shinier.
const float PRESSED_ROUGHNESS = 0.65;
// Roughness of a sparkling crystal. Lowering it makes the sparkles smaller and brighter.
const float CRYSTAL_ROUGHNESS = 0.16;
// Reflectance of snow without crystals, the default of Godot.
const float SNOW_SPECULAR = 0.5;
// Reflectance of a sparkling crystal. Raising it brightens the sparkles.
const float CRYSTAL_SPECULAR = 0.9;

// How even the snow is, from 0 on steep walls and raised, broken edges to 1 on level snow, pressed or not.
// upright is the cosine of the slope. relief is the height missing to the snow around it, in metres, so it is
// negative on a raised edge. Wide ranges keep the change soft.
float snow_evenness(float upright, float relief) {
	return smoothstep(WALL_UPRIGHT, LEVEL_UPRIGHT, upright) * smoothstep(BROKEN_EDGE, EVEN_EDGE, relief);
}

// Roughness before the coat. evenness comes from snow_evenness, packed_snow is 1 on pressed snow and facet is 1 on a
// crystal.
// Pressed snow is smoother and sparkles on purpose. This helps players judge depth, so keep it.
// Roughness follows how uneven the surface is, not whether something disturbed it: the level floor of a
// footprint stays smooth, and its broken edge is matte.
float snow_roughness(float evenness, float packed_snow, float facet) {
	float level = mix(fresh_roughness, PRESSED_ROUGHNESS, packed_snow);
	return mix(mix(UNEVEN_ROUGHNESS, level, evenness), CRYSTAL_ROUGHNESS, facet);
}

// ============ MAIN: grain of broken snow ============
// Metres that one repeat covers at a detail scale of 1, the TILE_SIZE of the snow scripts.
const float DETAIL_TILE = 6.0;
// Width of the small grains in metres.
const float GRAIN_SIZE = 0.008;
// Width of the lumps they form in metres.
const float LUMP_SIZE = 0.03;
// Width of a pixel on the snow in metres at which the grain starts to fade.
const float GRAIN_FADE_START = 0.003;
// Width at which it is gone. Raising it shows grain farther away, but it may shimmer there.
const float GRAIN_FADE_END = 0.009;
// How far the grain tilts the light. Raising it makes sunlit walls rougher.
const float GRAIN_TILT = 0.35;
// How much darker the hollows between the grains are. Raising it shows the grain more in the shade.
const float GRAIN_SHADE = 0.3;

// Random number from 0 to 1 for each whole cell.
float grain_cell(vec3 cell) {
	vec3 seed = fract(mod(cell, 1024.0) * vec3(0.1031, 0.1030, 0.0973));
	seed += dot(seed, seed.yzx + 33.33);
	return fract((seed.x + seed.y) * seed.z);
}

// Smooth noise at place, counted in cells. x and y are its slope along the ground and z its value from 0 to 1.
vec3 grain_noise(vec3 place) {
	vec3 cell = floor(place);
	vec3 f = place - cell;
	vec3 u = f * f * (3.0 - 2.0 * f);
	vec2 du = 6.0 * f.xy * (1.0 - f.xy);
	vec4 low = vec4(grain_cell(cell), grain_cell(cell + vec3(1, 0, 0)), grain_cell(cell + vec3(0, 1, 0)), grain_cell(cell + vec3(1, 1, 0)));
	cell.z += 1.0;
	vec4 high = vec4(grain_cell(cell), grain_cell(cell + vec3(1, 0, 0)), grain_cell(cell + vec3(0, 1, 0)), grain_cell(cell + vec3(1, 1, 0)));
	vec4 c = mix(low, high, u.z);
	return vec3(du * vec2(mix(c.y - c.x, c.w - c.z, u.y), mix(c.z - c.x, c.w - c.y, u.x)),
			mix(mix(c.x, c.y, u.x), mix(c.z, c.w, u.x), u.y));
}

// Sideways tilt of the grain in xy and how much it darkens the snow, from 0 to 1, in z.
// tile_uv counts DETAIL_TILE steps over the ground, height is in metres and evenness comes from snow_evenness.
// The noise fills space, so it does not stretch down steep walls. Grain disappears before it is smaller than a pixel,
// so it cannot shimmer, and level or distant snow skips the noise.
// Call it outside of branches, because it takes derivatives.
vec3 broken_snow_grain(vec2 tile_uv, float height, float evenness) {
	vec3 place = vec3(tile_uv * DETAIL_TILE, height);
	float pixel_width = max(length(dFdx(place)), length(dFdy(place)));
	float strength = broken_grain * (1.0 - evenness) * (1.0 - smoothstep(GRAIN_FADE_START, GRAIN_FADE_END, pixel_width));
	if (strength <= 0.0) {
		return vec3(0.0);
	}
	vec3 grain = mix(grain_noise(place / LUMP_SIZE), grain_noise(place / GRAIN_SIZE), 0.5);
	return strength * vec3(-grain.xy * GRAIN_TILT, (1.0 - grain.z) * GRAIN_SHADE);
}

// ============ MAIN: coat of fresh snow ============
// Roughness of fully coated snow. Lowering it narrows the highlight.
const float COAT_ROUGHNESS = 0.3;
// Reflectance of fully coated snow. Raising it brightens the highlight.
const float COAT_SPECULAR = 0.8;
// Strength at which the highlight is narrowest. A stronger coat widens and softens it instead, so that wet snow under
// a low sun does not get a bigger pure white patch. Weaker coats are not affected. 1 turns this limit off.
const float COAT_NARROWEST = 0.4;
// How fast the highlight widens above that strength. 0 keeps it as narrow as it is there.
const float COAT_WIDENING = 1.4;
// Height in metres below which snow has no coat, because something dug it out.
const float COAT_THIN = 0.15;
// Height from which it has the whole coat. Untouched snow is higher almost everywhere.
const float COAT_THICK = 0.45;

// Weight of the icy sheen, from 0 to 1. pressed is 1 on the floor of tracks, height is in metres and facing is the
// cosine between the smooth surface and the view. The coat sharpens the highlight the snow already has. CLEARCOAT would add a second
// highlight for every light instead. Looking down at the snow leaves it dull, so that it does not look wet.
float fresh_snow_coat(float evenness, float pressed, float height, float facing) {
	// The middle of a wide crater is no lower than the snow around it, but there is little snow left on the ground.
	pressed = max(pressed, 1.0 - smoothstep(COAT_THIN, COAT_THICK, height));
	float flat_view = 1.0 - clamp(facing, 0.0, 1.0);
	return fresh_coat * evenness * (1.0 - pressed) * flat_view * flat_view;
}

// Share of COAT_ROUGHNESS in the roughness for a weight of the coat. It rises with the weight up to COAT_NARROWEST and
// falls again above it. A weight above about 0.69 gives less than 0, which is rougher than snow without a coat.
float coat_narrowing(float coat) {
	return min(coat, COAT_NARROWEST) - COAT_WIDENING * max(coat - COAT_NARROWEST, 0.0);
}

// Shade snow and exposed ice. Tune crystal_strength for sparkle and normal_blur_radius for the
// gradient footprint.
void fragment() {
	vec2 UV_local = UV * (patch_extent.x > 0.0 ? patch_extent : vec2(tile_scale)) + UV_local_coordinates;
	vec3 base_normal = normalize(NORMAL);
	vec3 tangent = TANGENT;
	float handedness = dot(cross(base_normal, tangent), BINORMAL) < 0.0 ? -1.0 : 1.0;

	bool rebuilt = smooth_surface && preview_compression < 0.0;
	vec3 surface = rebuilt ? smooth_pixel(UV_local) : vec3(0.0);
	if (rebuilt || (preview_compression < 0.0 && !use_vertex_normals && !prototype_smooth_vertex_normal && update_normal_on_vertex_displace)) {
		vec2 slope = rebuilt ? surface.xy : fragment_height_gradient(UV_local);
		vec3 slope_x = vec3(1.0, 0.0, 0.0) + displacement_up * slope.x;
		vec3 slope_z = vec3(0.0, 0.0, 1.0) + displacement_up * slope.y;
		base_normal = normalize(mat3(VIEW_MATRIX) * MODEL_NORMAL_MATRIX * cross(slope_z, slope_x));
	}
	tangent = normalize(tangent - base_normal * dot(tangent, base_normal));
	vec3 binormal = cross(base_normal, tangent) * handedness;

	float compression = rebuilt ? surface.z : snow_depth(UV_local, 0.0);
	float height_fraction = 1.0 - clamp(compression, 0.0, 1.0);
	float local_height = height_fraction * max_height;
	vec2 tile_uv = patch_extent.x > 0.0 ? (UV_local - surface_bounds.xy) * detail_repeats : UV;
	vec2 detail_uv = tile_uv * detail_scale;
	// Reconstruct blue for two-channel compressed normal maps.
	vec2 detail_xy = texture(detail_normal_tex, detail_uv).rg * 2.0 - 1.0;
	float detail_z = sqrt(max(1.0 - dot(detail_xy, detail_xy), 0.0));
	vec3 detail_albedo = texture(detail_albedo_tex, detail_uv).rgb;
	vec2 detail_slope = detail_xy * detail_normal_strength;
	float normal_z = mix(1.0, detail_z, min(detail_normal_strength, 1.0));
	NORMAL = normalize(mat3(tangent, binormal, base_normal) * vec3(detail_slope, normal_z));

	float depth = patch_extent.x > 0.0 || preview_compression >= 0.0 ? compression : clamp(texture(snow_tex, UV_local).r - snowfall_offset, 0.0, 1.0);
	float depth_factor = pow(1.0 - depth, ice_tint_power);
	vec3 ice_color = mix(ice_shallow_color, ice_deep_color, depth_factor);
	
	
	
	float rim = 1.0 - clamp(dot(NORMAL, VIEW), 0.0, 1.0);
	float rim2 = rim * rim;
	float rim_fresnel = rim2 * rim2;
	ALBEDO = mix(ice_color, ice_color * detail_albedo, detail_albedo_strength);
	// ---- Rim, see the uniforms of the same name ----
	ALBEDO = mix(ALBEDO, vec3(1.0), snow_whiteness);
	ALBEDO = mix(ALBEDO, vec3(1.0), rim_fresnel * rim_whiteness);
	ALBEDO *= 1.0 + rim_strength * rim_fresnel;
	
	if (detail_downward_darkening > 0.0) {
		vec3 view_down = -VIEW_MATRIX[1].xyz;
		float facing_down = max(dot(NORMAL, view_down), 0.0);
		ALBEDO *= pow(1.0 - facing_down, detail_downward_darkening);
	}

	// Measure relief in metres, independent of the overall snow level and glow cutoff.
	// Derivatives must run before any pixel-dependent branch.
	vec2 grain = UV_local * vec2(textureSize(snow_tex, 0)) * 4.0;
	vec2 footprint = fwidth(grain);
	float resolved = 1.0 - smoothstep(0.35, 1.0, max(footprint.x, footprint.y));
	float packed_snow = 0.0;
	float relief = 0.0;
	float facet = 0.0;
	// Even a full-height neighbourhood cannot reach the relief threshold here.
	// View-space distance includes vertical separation. Skip four mip-3 taps
	// at long range, keeping compression tint and the independent glow average.
	float crystal_weight = crystal_strength;
	// Preserve depth tint, rim and thin-snow attenuation independently.
	float valley_weight = 1.0;
#ifdef TEST_RELIEF
	// Compare local height to a coarse neighbourhood in metres, including natural drifts.
	float depression = max(0.0, compression - snow_depth(UV_local, 3.0)) * max_height;
	valley_weight = smoothstep(0.005, 0.03, depression);
	crystal_weight *= valley_weight;
#else
	if (fade_by_pixel_size) {
		// Width in atlas texels per screen pixel. Valley shapes outlast individual facets.
		float width_texels = max(footprint.x, footprint.y) * 0.25;
		crystal_weight *= resolved;
		valley_weight = 1.0 - smoothstep(1.0, 4.0, width_texels);
	}
#endif
	if (fade_distant_crystals) {
		crystal_weight *= 1.0 - smoothstep(64.0, 256.0, dot(VERTEX, VERTEX));
	}
	// Pressed snow without the fade of the crystals. Only the coat needs it far away.
	float pressed = 0.0;
	if (max_height - local_height > PRESSED_START && (crystal_weight > 0.0 || fresh_coat > 0.0)) {
		relief = sample_average_snow_height(UV_local, 3.0) - local_height;
		pressed = smoothstep(PRESSED_START, PRESSED_FULL, relief);
		packed_snow = pressed * crystal_weight;
		if (packed_snow * resolved > 0.0) {
			vec3 seed = fract(floor(grain).xyx * vec3(0.1031, 0.1030, 0.0973));
			seed += dot(seed, seed.yxz + 33.33);
			vec3 random_facet = fract((seed.xxy + seed.yzz) * seed.zyx);
			facet = packed_snow * resolved * smoothstep(0.82, 0.95, random_facet.z);
			vec2 tilt = random_facet.xy - 0.5;
			NORMAL = normalize(NORMAL + facet * (tangent * tilt.x + binormal * tilt.y));
		}
	}
	// The slope before fine detail keeps the roughness from flickering.
	float evenness = snow_evenness(dot(base_normal, VIEW_MATRIX[1].xyz), relief * crystal_weight);
	ROUGHNESS = snow_roughness(evenness, packed_snow, facet);
	SPECULAR = mix(SNOW_SPECULAR, CRYSTAL_SPECULAR, facet);

	vec3 broken = broken_snow_grain(tile_uv, local_height, evenness);
	NORMAL = normalize(NORMAL + tangent * broken.x + binormal * broken.y);
	// Hollows between the grains also stay darker in the shade, where the normal alone shows little.
	ALBEDO *= 1.0 - broken.z;

	float coat = fresh_snow_coat(evenness, pressed, local_height, dot(base_normal, VIEW));
	ROUGHNESS = mix(ROUGHNESS, COAT_ROUGHNESS, coat_narrowing(coat));
	SPECULAR = mix(SPECULAR, COAT_SPECULAR, coat);

	// Full height saturates the ratio for any valid neighbourhood. Bare ice
	// has no glow. Keep implicit detail derivatives above this branch.
	float glow_factor = local_height > 0.0 ? 1.0 : 0.0;
	if (valley_weight > 0.0 && height_fraction > 0.0 && height_fraction < 1.0 && max_height > 0.0) {
		// At mip 6 the old offsets span only 1/16 texel per side.
		// Preserve the original kernel when the requested mip cannot fit.
		float average_height;
		if (glow_average_mip == 6.0 && atlas_bounds_6.z > 0.0) {
			average_height = (1.0 - snow_depth(UV_local, 6.0)) * max_height;
		} else {
			average_height = sample_average_snow_height(UV_local, glow_average_mip);
		}
		float ratio = clamp(local_height / max(average_height, 0.0001), 0.0, 1.0);
		float squared = ratio * ratio;
		glow_factor = glow_contrast == 4.0 ? squared * squared : pow(ratio, glow_contrast);
	}
	glow_factor = mix(step(0.00001, height_fraction), glow_factor, valley_weight);
	glow_factor *= smoothstep(0.0, glow_min_depth, height_fraction);

	vec3 ice_glow = ice_glow_color * ice_glow_strength * glow_factor;
	vec3 ambient_fill = ALBEDO * baked_ambient_fill;
	if (light_driven_ice_glow) {
		// Route half the glow tint through the built-in lighting and lightmap response.
		ice_glow *= 0.5;
		ALBEDO += ice_glow;
	}
	// Use the snow slope before fine normal detail to keep the fade smooth.
	// Slopes that face away keep a tiny value: pow(0) would drop the reduction to nothing there and draw their
	// glow at full strength behind a hard edge, which shows on crater rims when the sharpness is close to 0.
	float facing = clamp(dot(base_normal, VIEW), SMALLEST_FACING, 1.0);
	float reduction = emission_reduction_intensity * pow(facing, emission_reduction_sharpness);
	EMISSION = (ice_glow + ambient_fill) * (1.0 - reduction);
	}
	
//void light() {
	//float attenuation = max(strongest_attenuation, ATTENUATION);
	//float NdotL = clamp(dot(NORMAL, LIGHT), 0.0, 1.0);
	//vec3 base_diffuse = ALBEDO * LIGHT_COLOR * NdotL * ATTENUATION;
	//float smooth_attenuation = smoothstep(0.0, 1.0, attenuation);
	//vec2 UV_local = (UV * tile_scale) + UV_local_coordinates;
	//float depth = texture(snow_tex, UV_local).r;
	//float depth_factor = pow(1.0 - depth, ice_tint_power);
	//float shadow_dim = mix(1.0, smooth_attenuation, depth_factor * 0.5);
	//DIFFUSE_LIGHT = vec3(shadow_dim);
	////DIFFUSE_LIGHT += base_diffuse * 0.5;
//}
