@tool
@abstract
extends "unified_snow_layout.gd"
## Unified snow, layer 2 of 6. Falling snow and wind drifts.
##
## This layer only computes amounts and shapes. The collision layer applies them.

## Metres of snowfall that fell since the last time it was handed to the collision.
var pending_snowfall := 0.0

## Add one tick of storm snowfall. The atlas receives the same rate on the GPU.
func _collect_snowfall(delta: float) -> void:
	if SnowSurfaceManager.blizzard_active and not no_collision:
		pending_snowfall += SnowSurfaceManager.blizzard_accumulation_rate * delta * SNOW_MAX_HEIGHT

## Return the snowfall waiting to be applied, in metres, and start counting again from zero.
func _take_snowfall() -> float:
	var amount := pending_snowfall
	pending_snowfall = 0.0
	return amount

## Compute one normalized compression per collision vertex, row by row. The same samples shape the visible snow and
## the collision, and depend only on the noise seed and world position, so every peer gets identical drifts.[br]
## [param pitch] and [param wavelength] are the sizes in metres of the drifts and wind streaks. [param strength] and
## [param waves] blend them in.
func _sample_drifts(noise: FastNoiseLite, compression: float, amplitude: float,
		pitch: float, strength: float, wavelength: float, waves: float) -> PackedFloat32Array:
	var grid := cells + Vector2i.ONE
	var samples := PackedFloat32Array()
	samples.resize(grid.x * grid.y)
	# Tools also sample fields that are not in the scene yet.
	var origin := global_position if is_inside_tree() else position
	var start := Vector2(origin.x, origin.z) - metres * 0.5
	# Rotate into wind coordinates. Independent, low-frequency bends keep
	# neighbouring crests related without repeating a fixed wavelength.
	# Vary the characteristic scales a little per host seed. Keep the RNG
	# local so surface order and unrelated gameplay draws cannot affect snow.
	var variation := RandomNumberGenerator.new()
	variation.seed = noise.seed ^ 0x213af
	pitch *= variation.randf_range(0.94, 1.06)
	wavelength *= variation.randf_range(0.94, 1.06)
	var wind := Vector2.from_angle((noise.seed % 360) * TAU / 360.0)
	var crosswind := wind.orthogonal()
	var terrain := FastNoiseLite.new()
	terrain.seed = noise.seed ^ 0x5a731
	terrain.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	terrain.frequency = 1.0
	terrain.fractal_type = FastNoiseLite.FRACTAL_NONE
	var elevation := origin.y
	for z in grid.y:
		for x in grid.x:
			var point := start + Vector2(x, z) * spacing
			var detail := noise.get_noise_3d(point.x, elevation, point.y)
			var u := point.dot(wind)
			var v := point.dot(crosswind)
			var bend := terrain.get_noise_3d(u / 9.0, v / 9.0, elevation + 31.7)
			# Smooth regional offsets change spacing without seams or stretching
			# the pattern farther from the world origin.
			var patch := terrain.get_noise_3d(u / 13.0, v / 17.0, elevation + 56.3)
			var drift := detail
			if strength > 0.0:
				# Continuous lobes can join, split and cross any former cell boundary.
				var broad := terrain.get_noise_3d(u / pitch + bend * 0.32,
						v / (pitch * 1.27) + detail * 0.13 + patch * 0.12, elevation)
				var relief := tanh(broad * (1.85 + 0.22 * patch))
				drift = lerpf(detail, relief, strength * 0.74)
			if waves > 0.0:
				# Stretched noise produces wind streaks of varying length and width.
				var ridge := terrain.get_noise_3d(u / wavelength + bend * 0.65 - patch * 0.15,
						v / (wavelength * 3.2), elevation + 83.1)
				ridge *= 1.0 + 0.14 * (1.0 - ridge * ridge)
				drift = lerpf(drift, ridge, clampf(waves * (1.0 + 0.12 * patch), 0.0, 1.0))
			samples[z * grid.x + x] = compression - amplitude * clampf(drift, -1.0, 1.0)
	return samples

## Paint compression samples into this field's rectangle of the starting atlas. [param grid] is the number of samples
## along X and Z, which may be finer than the collision.
func _draw_drifts(atlas: Image, samples: PackedFloat32Array, grid := cells + Vector2i.ONE) -> void:
	var image := Image.create_from_data(grid.x, grid.y, false, Image.FORMAT_RF, samples.to_byte_array())
	# Grid endpoints are vertices. Crop the extra half-cell at each edge.
	var margin := Vector2i((Vector2(pixels.size) / Vector2(grid - Vector2i.ONE) * 0.5).round())
	var extent := pixels.size + margin * 2
	image.resize(extent.x, extent.y, Image.INTERPOLATE_BILINEAR)
	atlas.blit_rect(image, Rect2i(margin, pixels.size), pixels.position)
