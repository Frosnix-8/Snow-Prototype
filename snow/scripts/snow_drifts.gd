@tool
extends RefCounted
## The shape of wind drifts, and how they lie on painted snow.
##
## Fields use it when a match starts, and tools that prepare or show snow use it as well. It needs neither a field nor a
## scene, so such a tool can run without the rest of the snow system.

## Spreads the rows over all cores.
const Rows = preload("snow_rows.gd")

## Compute one normalized compression per collision vertex, row by row, for a field of [param metres] around
## [param origin] that has a vertex every [param spacing] metres. The same samples shape the visible snow and the
## collision, and depend only on the noise seed and world position, so every peer gets identical drifts.[br]
## [param compression] is the average level, from 0 (full snow) to 1 (bare ground), and [param amplitude] how far the
## drifts leave it. [param pitch] and [param wavelength] are the sizes in metres of the drifts and wind streaks.
## [param strength] and [param waves] blend them in. [param turn] is the turn of the field around the Y axis in radians. The
## drifts keep their place in the world under a turned field, so they go on without a seam in the field beside it.
static func sample(noise: FastNoiseLite, origin: Vector3, metres: Vector2, spacing: float, compression: float,
		amplitude: float, pitch: float, strength: float, wavelength: float, waves: float, turn := 0.0) -> PackedFloat32Array:
	var grid := Vector2i((metres / spacing).round()) + Vector2i.ONE
	# A positive turn around Y runs against the angles of a plane seen from above.
	var start := Vector2(origin.x, origin.z) + (-metres * 0.5).rotated(-turn)
	var along_x := Vector2(spacing, 0.0).rotated(-turn)
	var along_z := Vector2(0.0, spacing).rotated(-turn)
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
	var width := grid.x
	return Rows.gather(grid.y, width, func(first: int, end: int) -> PackedFloat32Array:
		var samples := PackedFloat32Array()
		samples.resize((end - first) * width)
		for z in range(first, end):
			for x in width:
				var point := start + along_x * x + along_z * z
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
				samples[(z - first) * width + x] = compression - amplitude * clampf(drift, -1.0, 1.0)
		return samples)

## Lay wind drifts over painted snow. Both are normalized compressions of the same grid. [param drifts] comes from
## [method sample] with an average level of 0 and the same [param amplitude], so it holds only how far the drifts leave the
## painted snow.[br]
## Snow thinner than twice the amplitude gets weaker drifts in proportion, and bare ground gets none. Drifts therefore
## never reach the ground and never put snow where the painter left none. Full snow only gets hollows.
static func lay_over(painted: PackedFloat32Array, drifts: PackedFloat32Array, amplitude: float) -> PackedFloat32Array:
	if amplitude <= 0.0:
		return painted
	assert(painted.size() == drifts.size())
	var full_effect := 1.0 / (amplitude * 2.0)
	return Rows.gather(painted.size(), 1, func(first: int, end: int) -> PackedFloat32Array:
		var result := painted.slice(first, end)
		for i in result.size():
			result[i] = maxf(result[i] + drifts[first + i] * minf((1.0 - result[i]) * full_effect, 1.0), 0.0)
		return result)
