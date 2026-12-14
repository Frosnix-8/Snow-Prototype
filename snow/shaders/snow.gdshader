shader_type spatial;
render_mode depth_draw_opaque, diffuse_lambert_wrap, specular_schlick_ggx; 

uniform sampler2D snow_tex : filter_linear_mipmap_anisotropic, repeat_disable;
uniform sampler2D snow_curve_intensity;
//height of the snow when at max height.
uniform float max_height : hint_range(0.0, 2.0, 0.1) = 2.0;
// Leaf center in body-local X/Z metres. Legacy meshes keep their own transforms.
instance uniform vec2 patch_center = vec2(0.0);
// Leaf footprint in local metres for matching coarse edge distances.
instance uniform vec2 leaf_size = vec2(0.0);
// Atlas UV origin and extent of this mesh. Zero extent selects legacy tile_scale.
instance uniform vec2 patch_extent = vec2(0.0);
// Complete surface bounds (min UV, max UV), shared by every quadtree leaf.
uniform vec4 surface_bounds = vec4(0.0, 0.0, 1.0, 1.0);
// Pin only the exterior vertex ring to compression 1, never internal LOD edges.
uniform bool snap_border = false;
// Fine intervals per neighbouring segment on the left, right, top and bottom.
instance uniform vec4 edge_strides = vec4(1.0);
// Number of intervals along a leaf edge, used to locate matching coarse vertices.
uniform float patch_segments = 64.0;
// Zero disables morphing on snippets, legacy surfaces and opted-out fields.
uniform float morph_levels = 0.0;
// Camera distance in metres at which the root can replace all its children.
uniform float root_distance = 1.0;
// Detail repeats per atlas UV unit, zero selects the original tile mapping.
uniform vec2 detail_repeats = vec2(0.0);
instance uniform vec2 UV_local_coordinates = vec2(0.0,0.0);
instance uniform int lod_level : hint_range(0, 6, 1) = 0;
// = 128 / 2048
uniform float tile_scale = 0.0625 ;
uniform bool update_normal_on_vertex_displace = true;


group_uniforms normal_blur;
uniform float normal_blur_radius : hint_range(1.0, 6.0, 0.1) = 2.0;
uniform int blur_quality : hint_range(1, 4, 1) = 2; // taps per axis = 2*quality+1
uniform bool use_vertex_normals = false;
group_uniforms detail;
uniform sampler2D detail_normal_tex : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D detail_albedo_tex : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform float detail_scale : hint_range(0.1, 32.0, 0.1) = 8.0;
uniform float detail_normal_strength : hint_range(0.0, 2.0, 0.05) = 0.5;
uniform float detail_albedo_strength : hint_range(0.0, 1.0, 0.05) = 0.3;
uniform float detail_downward_darkening : hint_range(0.0, 5.0, 0.1) = 0.2;
group_uniforms stylized_ice;
uniform vec3 ice_deep_color : source_color = vec3(0.05, 0.25, 0.65);
uniform vec3 ice_shallow_color : source_color = vec3(0.85, 0.95, 1.0);
uniform float ice_tint_power : hint_range(0.5, 4.0, 0.1) = 1.5;
uniform vec3 ice_glow_color : source_color = vec3(0.4, 0.75, 1.0);
uniform float minimum_glow_strength : hint_range(0.0, 1.0, 0.001) = 0.2;
uniform float ice_glow_strength : hint_range(0.0, 3.0, 0.001) = 1.0;
uniform float glow_contrast : hint_range(1.0, 8.0, 0.1) = 4.0;
uniform float ice_glow_sensitivity : hint_range(0.0, 10.0, 0.1) = 2.0;
uniform float glow_min_depth : hint_range(0.0, 0.3, 0.01) = 0.05;
uniform float glow_average_mip : hint_range(0.0, 6.0, 1.0) = 4.0;

varying vec3 world_position;
varying mat3 modelview_normal_matrix;
varying float strongest_attenuation;


// Limit the filter footprint to the reserved rectangle at each sampled mip.
float snow_depth(vec2 uv, float mip) {
	if (patch_extent.x == 0.0) {
		return textureLod(snow_tex, uv, mip).r;
	}
	vec2 texels = vec2(textureSize(snow_tex, 0));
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

// Samples the heightmap at a UV and returns world-space-scale height,
// using the same black=snow/white=compressed convention as everywhere else.
float sample_snow_height(vec2 uv) {
	return (1.0 - clamp(snow_depth(uv, 0.0), 0.0, 1.0)) * max_height;
}

float blur_1d(vec2 uv, vec2 direction, float texel_size) {
	float weights[9] = float[](1.0, 8.0, 28.0, 56.0, 70.0, 56.0, 28.0, 8.0, 1.0);
	float total_weight = 256.0; // sum of the weights above (2^8 binomial row)
	
	float h = 0.0;
	for (int i = -4; i <= 4; i++) {
		vec2 offset = direction * texel_size * normal_blur_radius * float(i);
		h += sample_snow_height(uv + offset) * weights[i + 4];
	}
	return h / total_weight;
}

float sample_snow_height_smooth(vec2 uv, float texel_size) {
	float h = 0.0;
	float total_weight = 0.0;
	
	// weight table for a 5x5 gaussian-ish kernel (rows/cols -2..2)
	float weights[5] = float[](1.0, 4.0, 6.0, 4.0, 1.0);
	
	for (int y = -2; y <= 2; y++) {
		for (int x = -2; x <= 2; x++) {
			float w = weights[x + 2] * weights[y + 2];
			vec2 offset = vec2(float(x), float(y)) * texel_size * normal_blur_radius;
			h += sample_snow_height(uv + offset) * w;
			total_weight += w;
		}
	}
	
	return h / total_weight;
}
// Derives a normal (and tangent) from the heightmap's local slope at uv,
// by sampling two neighboring texels and cross-producting the resulting
// tangent directions. Call this after displacing VERTEX, so the normal
// actually matches the deformed surface instead of the flat original.
void _update_snow_normal(vec2 uv, float texel_size, out vec3 out_normal, out vec3 out_tangent) {
	float center_height = sample_snow_height_smooth(uv, texel_size);
	float height_x = sample_snow_height_smooth(uv + vec2(texel_size, 0.0), texel_size);
	float height_y = sample_snow_height_smooth(uv + vec2(0.0, texel_size), texel_size);
	
	vec3 tangent_x = vec3(1.0, (height_x - center_height) / texel_size, 0.0);
	vec3 tangent_y = vec3(0.0, (height_y - center_height) / texel_size, 1.0);
	
	out_normal = normalize(cross(tangent_y, tangent_x));
	out_tangent = normalize(tangent_x);
}
void update_snow_normal(
	vec2 uv,
	float texel_size,
	out vec3 out_normal,
	out vec3 out_tangent,
	out vec3 out_binormal
) {
	float lod_scale = float(1 << lod_level);

	float sample_step = texel_size * lod_scale;
	float blur_step = sample_step * 0.5;

	float height_x_minus = 0.0;
	float height_x_plus = 0.0;
	float height_y_minus = 0.0;
	float height_y_plus = 0.0;

	float weight_sum = 0.0;

	vec3 detail_normal_sum = vec3(0.0);

	for (int y = -blur_quality; y <= blur_quality; y++) {
		for (int x = -blur_quality; x <= blur_quality; x++) {

			vec2 offset =
				vec2(float(x), float(y)) * blur_step;

			float sigma = max(normal_blur_radius, 0.001);

			float w = exp(
				-float(x * x + y * y) /
				(2.0 * sigma * sigma)
			);

			// Your existing snow height samples...

			vec2 detail_uv = (uv / tile_scale) * detail_scale;
			vec2 detail_offset = (offset / tile_scale) * detail_scale;

			vec3 detail_normal = texture(
				detail_normal_tex,
				detail_uv + detail_offset
			).rgb * 2.0 - 1.0;

			detail_normal_sum += detail_normal * w;

			weight_sum += w;
		}
	}

	vec3 detail_normal = normalize(
		detail_normal_sum / max(weight_sum, 0.0001)
	);

	height_x_minus /= weight_sum;
	height_x_plus  /= weight_sum;
	height_y_minus /= weight_sum;
	height_y_plus  /= weight_sum;

	float gx =
		(height_x_plus - height_x_minus) /
		(2.0 * sample_step);

	float gy =
		(height_y_plus - height_y_minus) /
		(2.0 * sample_step);

	vec3 tangent_x = normalize(vec3(1.0, gx, 0.0));
	vec3 tangent_y = normalize(vec3(0.0, gy, 1.0));

	vec3 normal = normalize(
		cross(tangent_y, tangent_x)
	);

	out_normal = normal;
	out_tangent = tangent_x;
	out_binormal = tangent_y;
}
float sample_average_snow_height(vec2 uv, float mip) {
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
// Pinned corners must contribute zero to both ends of a stitched segment.
float vertex_height(vec2 uv) {
	vec2 edge = min(uv - surface_bounds.xy, surface_bounds.zw - uv);
	if (snap_border && min(edge.x, edge.y) <= 0.0000001) {
		return 0.0;
	}
	return sample_snow_height(uv);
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
// Blend in the last quarter of each split radius. A stitched edge evaluates
// its neighbour's minimum LOD at both endpoints before linear interpolation.
float morph_height(vec2 uv, vec3 offset_m, float minimum_lod) {
	if (morph_levels == 0.0 || minimum_lod >= morph_levels) {
		return vertex_height(uv);
	}
	float distance_m = length(offset_m);
	float ratio = distance_m / root_distance;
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

void vertex() {
	// Project shared vertices through a single model-view matrix for the entire field.
	VERTEX.xz += patch_center;
	vec2 UV_local = (UV * (patch_extent.x > 0.0 ? patch_extent : vec2(tile_scale))) + UV_local_coordinates;
	vec3 local_up = normalize((inverse(MODEL_MATRIX) * vec4(0.0, 1.0, 0.0, 0.0)).xyz);
	
	vec3 offset_m = VERTEX - (inverse(MODEL_MATRIX) * MAIN_CAM_INV_VIEW_MATRIX[3]).xyz;
	float final_height;
	// On a fine edge interpolate between the same two displaced vertices as its neighbour.
	float stride = UV.x == 0.0 ? edge_strides.x : (UV.x == 1.0 ? edge_strides.y : 1.0);
	bool vertical = stride > 1.0;
	if (!vertical) {
		stride = UV.y == 0.0 ? edge_strides.z : (UV.y == 1.0 ? edge_strides.w : 1.0);
	}
	if (stride > 1.0) {
		float fraction = fract((vertical ? UV.y : UV.x) * patch_segments / stride);
		vec2 step_uv = (vertical ? vec2(0.0, patch_extent.y) : vec2(patch_extent.x, 0.0)) * stride / patch_segments;
		vec2 start_uv = UV_local - step_uv * fraction;
		vec2 step_m = (vertical ? vec2(0.0, 1.0) : vec2(1.0, 0.0)) * leaf_size * stride / patch_segments;
		vec3 delta_m = vec3(step_m.x, 0.0, step_m.y);
		vec3 start_m = offset_m - delta_m * fraction;
		float neighbour = float(lod_level) + log2(stride);
		final_height = mix(morph_height(start_uv, start_m, neighbour),
			morph_height(start_uv + step_uv, start_m + delta_m, neighbour), fraction);
	} else {
		final_height = morph_height(UV_local, offset_m, float(lod_level));
	}
	VERTEX = VERTEX + local_up * final_height;
	
	if (use_vertex_normals && update_normal_on_vertex_displace) {
		float texel_size = 1.0 / float(textureSize(snow_tex, 0).x); // one atlas texel, in local UV units
		vec3 new_normal;
		vec3 new_tangent;
		_update_snow_normal(UV_local, texel_size, new_normal, new_tangent);
		
		NORMAL = new_normal;
		TANGENT = new_tangent;
		BINORMAL = normalize(cross(NORMAL, TANGENT));
	}
	modelview_normal_matrix = MODELVIEW_NORMAL_MATRIX;
	world_position = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}


void fragment() {
	mat3 tbn = mat3(TANGENT, BINORMAL, NORMAL);

	vec2 UV_local = (UV * (patch_extent.x > 0.0 ? patch_extent : vec2(tile_scale))) + UV_local_coordinates;
	float local_height = sample_snow_height(UV_local);


	vec2 detail_uv = (patch_extent.x > 0.0 ? (UV_local - surface_bounds.xy) * detail_repeats : UV) * detail_scale;

	vec3 detail_normal =
	texture(detail_normal_tex, detail_uv).rgb * 2.0 - 1.0;

	vec3 detail_albedo =
	texture(detail_albedo_tex, detail_uv).rgb;

	
	
	NORMAL_MAP = detail_normal;
	NORMAL_MAP_DEPTH = detail_normal_strength;
	NORMAL_MAP = detail_normal;
	
	if (!use_vertex_normals && update_normal_on_vertex_displace){
		float texel_size = 1.0 / float(textureSize(snow_tex, 0).x);

		vec3 snow_normal;
		vec3 snow_tangent;
		vec3 snow_binormal;

		update_snow_normal(
			UV_local,
			texel_size,
			snow_normal,
			snow_tangent,
			snow_binormal
		);
		
	
	
		NORMAL = normalize(
			modelview_normal_matrix * snow_normal
		);

		TANGENT = normalize(
			modelview_normal_matrix * snow_tangent
		);

		BINORMAL = normalize(
			modelview_normal_matrix * snow_binormal
		);
	}

	float depth = patch_extent.x > 0.0 ? snow_depth(UV_local, 0.0) : texture(snow_tex, UV_local).r;
	float detail_reductor_factor;
	float depth_factor = pow(1.0 - depth, ice_tint_power);
	vec3 ice_color = mix(ice_shallow_color, ice_deep_color, depth_factor);
	
	
	
	float rim_fresnel = pow(1.0 - clamp(dot(NORMAL, VIEW), 0.0, 1.0), 4.0);
	ALBEDO = mix(ice_color, ice_color * detail_albedo, detail_albedo_strength);
	ALBEDO = mix(ALBEDO, vec3(1.0), rim_fresnel * 0.5);
	
	if (detail_downward_darkening > 0.0) {
		vec3 local_normal = normalize(tbn * NORMAL_MAP);
		vec3 view_down = normalize((VIEW_MATRIX * vec4(0.0, -1.0, 0.0, 0.0)).xyz);
		float facing_down = clamp(dot(local_normal, view_down), 0.0, 1.0);
		facing_down = pow(facing_down, detail_downward_darkening);
		ALBEDO *= facing_down;
	}

	;
	float average_height = sample_average_snow_height(UV_local, glow_average_mip);

	float ratio = local_height / max(average_height, 0.0001);

	// ratio >= 1: local is at/above the surrounding average (homogeneous or a bump) -> full glow
	// ratio < 1: local is a depression relative to surroundings -> occlusion curve
	float glow_factor = pow(clamp(ratio, 0.0, 1.0), glow_contrast);

	// low-snow cutoff: kill glow when almost no snow is left, overriding the ratio rule
	float depth_cutoff = smoothstep(0.0, glow_min_depth, local_height / max_height);
	glow_factor *= depth_cutoff;

	//float glow_fresnel = pow(
		//1.0 - clamp(dot(NORMAL, VIEW), 0.0, 1.0),
		//ice_glow_sensitivity
	//);
	float glow_fresnel = 1.0; //glow has been simplified since I never use it the way fresnels are supposed to.
	

	EMISSION = ice_glow_color * glow_fresnel * ice_glow_strength * glow_factor;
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
