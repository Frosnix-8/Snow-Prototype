// Smooth height and slope of the snow, shared by the visible surface and its shadow caster.
//
// The atlas and the mesh never have the same density. Reading the nearest texels with a bilinear filter shows
// texel-sized facets where the mesh is finer, and picks heights at random where it is coarser. This file instead
// rebuilds a continuous surface at whatever scale the caller needs:
// - Four bilinear taps, one mip texel apart, add up to a quadratic B-spline. It has no facets, and the same
//   four taps give its exact slope, so shading always matches the shape.
// - The mip follows the spacing of the samples. Trilinear filtering keeps fractional mips continuous.
// Needs snow_tex, snowfall_offset, max_height, surface_bounds and patch_extent, which the including shader declares.

// Spacing of the vertices as an atlas mip: x at one metre from the camera, plus y for each doubling of the distance,
// but never less than z. It depends on nothing but the distance, so leaves of different density agree along their seams.
uniform vec3 vertex_spacing = vec3(0.0);

// Highest mip that still describes a shape. Above it, craters turn into gentle dips.
const float LAST_HEIGHT_MIP = 5.0;

// Spacing of the vertices offset_m metres from the camera, as an atlas mip. Measure to the middle of the snow.
float spacing_mip(vec3 offset_m) {
	return max(vertex_spacing.x + vertex_spacing.y * 0.5 * log2(max(dot(offset_m, offset_m), 0.01)), vertex_spacing.z);
}

// Mip whose texels cover as much of the atlas as one pixel. The area keeps grazing views sharp,
// where the longer side alone would blur them.
float pixel_mip(vec2 uv) {
	vec2 texels = vec2(textureSize(snow_tex, 0));
	vec2 dx = dFdx(uv) * texels;
	vec2 dy = dFdy(uv) * texels;
	return clamp(0.5 * log2(max(abs(dx.x * dy.y - dx.y * dy.x), 1.0)), 0.0, LAST_HEIGHT_MIP);
}

// Rebuild the surface around uv. X and Y hold the slope in metres of height per atlas UV, Z the compression from 0 to 1.
vec3 smooth_snow(vec2 uv, float mip) {
	vec2 step_uv = exp2(mip) / vec2(textureSize(snow_tex, 0));
	vec2 lo = vec2(-1.0e6);
	vec2 hi = vec2(1.0e6);
	if (patch_extent.x > 0.0) {
		// Stay off the neighbouring reservations at the coarser of both blended mips.
		vec2 cell = vec2(exp2(ceil(mip))) / vec2(textureSize(snow_tex, 0));
		lo = (ceil(surface_bounds.xy / cell - 0.01) + 0.5) * cell;
		hi = (floor(surface_bounds.zw / cell + 0.01) - 0.5) * cell;
	}
	vec2 near = clamp(uv - 0.5 * step_uv, lo, hi);
	vec2 far = clamp(uv + 0.5 * step_uv, lo, hi);
	vec4 taps = vec4(
		textureLod(snow_tex, near, mip).r,
		textureLod(snow_tex, vec2(far.x, near.y), mip).r,
		textureLod(snow_tex, vec2(near.x, far.y), mip).r,
		textureLod(snow_tex, far, mip).r);
	taps = clamp(taps - snowfall_offset, 0.0, 1.0);
	// Compression falls where the height rises.
	vec2 slope = vec2(taps.x + taps.z - taps.y - taps.w, taps.x + taps.y - taps.z - taps.w) * 0.5 * max_height / step_uv;
	return vec3(slope, dot(taps, vec4(0.25)));
}
