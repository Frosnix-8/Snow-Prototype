@tool
extends RefCounted
## The shape of wind drifts.
##
## Fields use it when a match starts, and tools that prepare snow use it as well. It needs neither a field nor a scene, so
## such a tool can run without the rest of the snow system.

## Compute one normalized compression per collision vertex, row by row, for a field of [param metres] around
## [param origin] that has a vertex every [param spacing] metres. The same samples shape the visible snow and the
## collision, and depend only on the noise seed and world position, so every peer gets identical drifts.[br]
## [param compression] is the average level, from 0 (full snow) to 1 (bare ground), and [param amplitude] how far the
## drifts leave it. [param pitch] and [param wavelength] are the sizes in metres of the drifts and wind streaks.
## [param strength] and [param waves] blend them in.
static func sample(noise: FastNoiseLite, origin: Vector3, metres: Vector2, spacing: float, compression: float,
		amplitude: float, pitch: float, strength: float, wavelength: float, waves: float) -> PackedFloat32Array:
	var grid := Vector2i((metres / spacing).round()) + Vector2i.ONE
	var samples := PackedFloat32Array()
	samples.resize(grid.x * grid.y)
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
