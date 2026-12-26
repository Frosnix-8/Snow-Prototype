// Shadow-only coarse snow grid. The visible material handles normals and lighting.
shader_type spatial;
render_mode unshaded, depth_draw_opaque;

#include "res://addons/dynamic-interactible-snow/snow/shaders/snow_outline.gdshaderinc"

global uniform float snowfall_offset;
uniform sampler2D snow_tex : filter_linear, repeat_disable;
uniform float max_height = 2.0;
instance uniform vec2 patch_center;
instance uniform vec2 leaf_size;
instance uniform vec2 patch_extent;
instance uniform vec4 surface_bounds;
instance uniform bool snap_border;
instance uniform float corner_radius;
instance uniform vec4 edge_strides = vec4(1.0);
instance uniform vec2 patch_segments;
instance uniform vec2 UV_local_coordinates;

void vertex() {
	vec2 grid = round(UV * patch_segments);
	float sx = grid.y == 0.0 ? edge_strides.z : (grid.y == patch_segments.y ? edge_strides.w : 1.0);
	float sy = grid.x == 0.0 ? edge_strides.x : (grid.x == patch_segments.x ? edge_strides.y : 1.0);
	vec2 stride = vec2(sx, sy);
	vec2 patch_uv = floor(grid / stride) * stride / patch_segments;
	VERTEX.xz = (patch_uv - vec2(0.5)) * leaf_size + patch_center;
	float outline_share = 1.0;
	if (corner_radius > 0.0) {
		vec2 metres = (surface_bounds.zw - surface_bounds.xy) / patch_extent * leaf_size;
		vec2 place = snow_inside_outline(VERTEX.xz, metres, corner_radius);
		patch_uv += (place - VERTEX.xz) / leaf_size;
		VERTEX.xz = place;
		outline_share = snow_outline_share(place, metres, corner_radius);
	}
	vec2 atlas_uv = patch_uv * patch_extent + UV_local_coordinates;
	vec2 edge = min(atlas_uv - surface_bounds.xy, surface_bounds.zw - atlas_uv);
	if (!snap_border || min(edge.x, edge.y) > 0.0000001) {
		vec2 texels = vec2(textureSize(snow_tex, 0));
		vec2 lo = (ceil(surface_bounds.xy * texels) + 0.5) / texels;
		vec2 hi = (floor(surface_bounds.zw * texels) - 0.5) / texels;
		float compression = textureLod(snow_tex, clamp(atlas_uv, lo, hi), 0.0).r;
		vec3 local_up = normalize((inverse(MODEL_MATRIX) * vec4(0.0, 1.0, 0.0, 0.0)).xyz);
		VERTEX += local_up * (1.0 - clamp(compression - snowfall_offset, 0.0, 1.0)) * max_height * outline_share;
	}
}
