extends Node3D
## Checks physical snow: rims, collapsing walls, loss of volume, borders and the match between atlas and collision.
##
## Needs a rendering device. Add [code]-- part=checks[/code], [code]paths[/code], [code]sources[/code],
## [code]cost[/code], [code]values[/code] or [code]pictures[/code] to run one part. Checks and sources can run side by side, but then their times mean nothing.
## [code]out=/some/folder[/code] is where the pictures go. Without it there are none.

const FIELD := preload("../scenes/unified_snow.tscn")
const Physics := preload("snow_physics.gd")
## Compression before the stamps, so the snow starts one metre deep.
const START := 0.5

var field: Node3D
var gpu: Node
var failures := 0
## Displayed atlas as half floats, read back after the last run.
var atlas := PackedByteArray()
## Slowest cluster batch in milliseconds.
var slowest := 0.0

## Run every scenario on one field.
func _ready() -> void:
	gpu = SnowComputeManager
	gpu.set_process(false)
	field = FIELD.instantiate()
	field.use_thread = false
	add_child(field)
	field.set_physics_process(false)
	await get_tree().process_frame
	var part := _argument("part")
	var parts: Dictionary[String, Callable] = {"checks": _checks, "paths": _paths, "sources": _sources, "cost": _measure, "values": _values, "pictures": _pictures}
	for title in parts:
		if part.is_empty() or part == title:
			await parts[title].call()
	if failures == 0:
		print("Snow physics checks passed")
	get_tree().quit(int(failures > 0))

## Value of a [code]name=value[/code] argument after the double dash, or an empty string.
func _argument(title: String) -> String:
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with(title + "="):
			return argument.trim_prefix(title + "=")
	return ""

## Rims, walls, repeated stamps, borders, refills and workers.
func _checks() -> void:
	field.physical = true
	gpu.physical = true
	# One crater: lower in the middle, higher around it, less snow in total.
	await _run(func() -> void: field.compress_by_depth(Vector3(3, 0, 3), 1.0, 5.0))
	_compare("crater")
	_check(_ground(Vector2(3, 3)) < 0.1, "The crater reaches the ground")
	var rim := 0.0
	for i in 40:
		rim = maxf(rim, _ground(Vector2(3 + i * 0.1, 3)))
	_check(rim > 1.05, "Snow piles up beside a crater, peak %.2f m" % rim)
	var kept := _kept(Vector2(3, 3), 5.0)
	_check(kept.x > 0.2 and kept.x < 0.5, "Collision keeps %.2f of the displaced snow" % kept.x)
	_check(kept.y > 0.2 and kept.y < 0.5, "Atlas keeps %.2f of the displaced snow" % kept.y)

	# A crater that comes after a pile has grown leaves as much of it as would have fallen on its floor.
	for raised: float in [0.3, -0.1]:
		await _run(func() -> void: field.dig_crater(Vector3(3, 0.3, 3), 5.0, 0.1, true, raised))
		_compare("crater raised by %.1f m" % raised)
		_check(absf(_ground(Vector2(3, 3)) - 0.1 - raised) < 0.03, "The floor lies %.2f m high" % _ground(Vector2(3, 3)))

	# A footprint is about as large as one collision cell. Only the atlas shows its rim well.
	await _run(func() -> void: field.compress_by_depth(Vector3(-5, 0, 2), 0.8, 0.7))
	_compare("footprint")

	# In snow half as deep as a full stamp, a pit is half as wide as its stamp. Two pits leave either a narrow wall or a broad one between them.
	for gap: float in [0.5, 5.0]:
		var dig := func() -> void:
			for side: float in [-1.0, 1.0]:
				for z in 13:
					field.compress_by_depth(Vector3(side * (gap * 0.5 + 0.6), 0, (z - 6) * 0.5), 1.0, 2.4)
		field.physical = false
		gpu.physical = false
		await _run(dig)
		var shoulder := Vector2(0.25, 0)
		var plain := Vector2(_ground(Vector2.ZERO), _drawn(Vector2.ZERO))
		var plain_side := Vector2(_ground(shoulder), _drawn(shoulder))
		field.physical = true
		gpu.physical = true
		await _run(dig)
		var after := Vector2(_ground(Vector2.ZERO), _drawn(Vector2.ZERO))
		var side := Vector2(_ground(shoulder), _drawn(shoulder))
		_compare("wall %.1f m" % gap)
		print("PHYSICAL wall ", gap, " plain ", plain, " physical ", after, ", sides ", plain_side, " to ", side)
		if gap < 1.0:
			# The rims of both pits first raise the wall, so its top loses less than its sides.
			_check(after.x < plain.x - 0.05 and after.y < plain.y - 0.05, "A narrow wall loses height")
			_check(side.x < plain_side.x * 0.85 and side.y < plain_side.y * 0.85, "A narrow wall collapses")
		else:
			_check(after.x > plain.x - 0.03 and after.y > plain.y - 0.03, "A broad bank stands")

	# Walking in place must not raise the surroundings forever.
	await _run(func() -> void: field.compress_by_depth(Vector3(2, 0, -2), 0.8, 1.7))
	var once := _volume(Vector2(2, -2), 4.0)
	await _run(func() -> void:
		for i in 60:
			field.compress_by_depth(Vector3(2, 0, -2), 0.8, 1.7))
	var often := _volume(Vector2(2, -2), 4.0)
	print("PHYSICAL repeated volume ", once, " to ", often)
	_check(often.x <= once.x + 0.01 and often.y <= once.y + 0.02, "Repeated stamps add no snow")

	# Chunk corners and the border of the field.
	await _run(func() -> void:
		field.compress_by_depth(Vector3(12.1, 0, 11.9), 1.0, 4.0)
		field.compress_by_depth(Vector3(47.5, 0, 0), 1.0, 4.0))
	_compare("seam and border")
	for key: Vector2i in field.chunks:
		var here: PackedFloat32Array = field.chunks[key].collision_heights()
		for step: Vector2i in [Vector2i.RIGHT, Vector2i.DOWN]:
			if field.chunks.has(key + step):
				var there: PackedFloat32Array = field.chunks[key + step].collision_heights()
				var side: int = field.chunk_cells
				for i in side + 1:
					var a: float = here[i * (side + 1) + side] if step.x else here[side * (side + 1) + i]
					var b: float = there[i * (side + 1)] if step.x else there[i]
					if a != b:
						_check(false, "Seam between %s and %s" % [key, key + step])
						break

	# What one moving player costs: a trail stamp every other tick, on this thread.
	SnowSurfaceManager.reset_all_snow(START)
	for physical: bool in [false, true]:
		field.physical = physical
		var times := PackedFloat32Array()
		for i in 120:
			if i % 2 == 0:
				field.compress_by_depth(Vector3(-20 + i * 0.1, 0, 20 + int(physical) * 6), 0.85, 1.7)
			var start := Time.get_ticks_usec()
			field._start_chunk_workers()
			times.append((Time.get_ticks_usec() - start) / 1000.0)
		times.sort()
		print("PHYSICAL walker batch ms, physical ", physical, ": median ", times[60], " worst ", times[-1])

	# Weather fills everything back up.
	await _run(func() -> void:
		field.compress_by_depth(Vector3(3, 0, 3), 1.0, 5.0)
		field.pending_snowfall = 2.0
		gpu.ambient_accumulation_enabled = true
		gpu.ambient_accumulation_rate = 0.5, 180)
	gpu.ambient_accumulation_enabled = false
	_check(_ground(Vector2(3, 3)) == 2.0 and _drawn(Vector2(3, 3)) > 1.99, "Snowfall refills a crater")

	# Identical results on workers, when the batches start at the same moments.
	var reference := PackedFloat32Array()
	for threaded: bool in [false, true]:
		field.use_thread = threaded
		SnowSurfaceManager.reset_all_snow(START)
		_fight()
		for i in 30:
			field.publish_collision_now()
		if threaded:
			_check(field.published_heights == reference, "Workers match the main thread")
		else:
			reference = field.published_heights
			# Compare the fingerprints before and after a change that should leave the snow alone. They depend on the machine.
			print("PHYSICAL fingerprint of the collision ", hash(reference))
	for physical: bool in [false, true]:
		field.physical = physical
		gpu.physical = physical
		await _run(_fight)
		_compare("fight" if physical else "plain fight")
		print("PHYSICAL fingerprint of the atlas ", hash(atlas))
	print("PHYSICAL slowest batch ms ", slowest)

## Pieces of a tunnel that arrive in other groups must leave the same snow behind. The game digs with
## [method SnowSurface.dig_path]. The line for separate stamps shows how much it matters.
func _paths() -> void:
	field.physical = true
	gpu.physical = true
	field.use_thread = false
	for as_path: bool in [false, true]:
		var even := await _dig_tunnel(1, as_path)
		var even_atlas := atlas
		_compare("tunnel, as a path: %s" % as_path)
		for ticks: int in [2, 5, 13, 25]:
			var grouped := await _dig_tunnel(ticks, as_path)
			var apart := _difference(even, grouped)
			var drawn := _drawn_difference(even_atlas, atlas)
			print("PHYSICAL tunnel as a path %s, groups of %d ticks: collision %.4f m mean, %.3f m worst, atlas %.4f m mean, %.3f m worst"
					% [as_path, ticks, apart.x, apart.y, drawn.x, drawn.y])
			_check(not as_path or apart.y < 0.001, "The collision of a path does not depend on the groups")
			# The steps in which the atlas settles differ a little with the moment at which they start.
			_check(not as_path or drawn.x < 0.01 and drawn.y < 0.1, "The atlas of a path hardly depends on the groups")

## Dig a tunnel of 14 m at 30 m/s. Its pieces arrive together every [param ticks] physics ticks. Returns the collision.
func _dig_tunnel(ticks: int, as_path: bool) -> PackedFloat32Array:
	SnowSurfaceManager.reset_all_snow(START)
	gpu.publish_initial_atlas()
	var due: Array[Vector3] = []
	var frame := 0
	while frame < 30 or not due.is_empty() or not field.loose_cells.is_empty() or not field.waiting_cells.is_empty() \
			or not gpu.settling.is_empty() or not gpu.waiting_tiles.is_empty():
		if frame < 28:
			due.append(Vector3(frame * 0.5 - 7.0, 0.8, frame * 0.1))
		if frame % ticks == ticks - 1:
			for place in due:
				if as_path:
					field.dig_path(place, -1.2, 4.0)
				else:
					field.compress_to_height(place, -1.2, 4.0)
			due.clear()
		field._physics_process(1.0 / 60.0)
		gpu._process(1.0 / 60.0)
		if frame % 10 == 0:
			await get_tree().process_frame
		frame += 1
		if frame > 1200:
			_check(false, "The tunnel comes to rest")
			break
	field.publish_collision_now()
	while not gpu.tile_life.is_empty() or gpu.settle_frames_left > 0:
		gpu._process(1.0 / 60.0)
		await get_tree().process_frame
	atlas = gpu.rd.texture_get_data(gpu.displayed_atlas_texture, 0)
	print("PHYSICAL tunnel at rest after %d ticks" % frame)
	return field.published_heights

## Mean difference in metres of the heights that differ or were dug, and the largest one.
func _difference(a: PackedFloat32Array, b: PackedFloat32Array) -> Vector2:
	var sum := 0.0
	var worst := 0.0
	var count := 0
	for i in a.size():
		if absf(a[i] - 1.0) > 0.01 or absf(b[i] - 1.0) > 0.01:
			sum += absf(a[i] - b[i])
			worst = maxf(worst, absf(a[i] - b[i]))
			count += 1
	return Vector2(sum / maxi(count, 1), worst)

## The same for two atlas pictures, on a grid of 10 cm around the tunnel.
func _drawn_difference(a: PackedByteArray, b: PackedByteArray) -> Vector2:
	var heights: Array[PackedFloat32Array] = [PackedFloat32Array(), PackedFloat32Array()]
	var pictures := [a, b]
	for n in 2:
		atlas = pictures[n]
		for y in range(-50, 71):
			for x in range(-110, 111):
				heights[n].append(_drawn(Vector2(x, y) * 0.1))
	return _difference(heights[0], heights[1])

## Some of everything a match does.
func _fight() -> void:
	var random := RandomNumberGenerator.new()
	random.seed = 7
	# Two trenches with a narrow wall between them.
	for z in 12:
		for side: float in [-0.85, 0.85]:
			field.compress_by_depth(Vector3(2 + side, 0, 5 - z * 0.4), 1.0, 2.4)
	for i in 6:
		field.dig_crater(Vector3(random.randf_range(-9, 9), 0.6, random.randf_range(-9, 9)), random.randf_range(2.5, 5.0), 1.0)
	for walker in 4:
		var at := Vector3(random.randf_range(-8, 8), 0, random.randf_range(-8, 8))
		var heading := random.randf() * TAU
		for i in 40:
			at += Vector3(cos(heading), 0, sin(heading)) * 0.35
			heading += random.randf_range(-0.2, 0.2)
			field.compress_by_depth(at, 0.85, 1.7)

## Reset, apply [param edits] and step both sides until they rest.
func _run(edits: Callable, frames := 150) -> void:
	_reset()
	edits.call()
	for frame in frames:
		var start := Time.get_ticks_usec()
		if field.batch == null and field.physical:
			field._start_chunk_workers()
			if not field.use_thread:
				slowest = maxf(slowest, (Time.get_ticks_usec() - start) / 1000.0)
		field._physics_process(1.0 / 60.0)
		gpu._process(1.0 / 60.0)
		if frame % 10 == 0:
			await get_tree().process_frame
	while field.physical and not field.loose_cells.is_empty() and frames < 600:
		field.publish_collision_now()
		frames += 1
	field.publish_collision_now()
	_check(frames < 600, "The collision comes to rest")
	# The displayed snow eases towards the target. Wait until it arrives.
	while not gpu.tile_life.is_empty() or gpu.settle_frames_left > 0:
		gpu._process(1.0 / 60.0)
		await get_tree().process_frame
	atlas = gpu.rd.texture_get_data(gpu.displayed_atlas_texture, 0)

## Put the snow back to the start of a scenario.
func _reset() -> void:
	SnowSurfaceManager.reset_all_snow(START)
	gpu.publish_initial_atlas()

## Collision height at a position in metres, from the nearest sample.
func _ground(at: Vector2) -> float:
	var cell := Vector2i(((at + field.metres * 0.5) / field.spacing).round())
	return field.published_heights[cell.y * (field.cells.x + 1) + cell.x]

## Atlas height at a position in metres.
func _drawn(at: Vector2) -> float:
	var uv: Vector2 = field.local_to_atlas_uv(at / field.metres + Vector2(0.5, 0.5))
	var pixel := Vector2i(uv * gpu.atlas_resolution).clamp(field.pixels.position, field.pixels.end - Vector2i.ONE)
	return (1.0 - clampf(atlas.decode_half(2 * (pixel.y * gpu.atlas_resolution + pixel.x)) - gpu.snowfall_offset, 0.0, 1.0)) * 2.0

## Cubic metres in a square, for the collision and the atlas.
func _volume(center: Vector2, half: float) -> Vector2:
	var sum := Vector2.ZERO
	var step := 0.05
	var count := int(half * 2.0 / step)
	for y in count:
		for x in count:
			sum.y += _drawn(center + Vector2(x + 0.5, y + 0.5) * step - Vector2.ONE * half) * step * step
	count = int(half * 2.0 / field.spacing)
	for y in count:
		for x in count:
			sum.x += _ground(center + Vector2(x, y) * field.spacing - Vector2.ONE * half) * field.spacing * field.spacing
	return sum

## Volume above the original surface relative to the volume below it, for the collision and the atlas.
func _kept(center: Vector2, half: float) -> Vector2:
	var up := Vector2.ZERO
	var down := Vector2.ZERO
	var count := int(half * 2.0 / 0.05)
	for y in count:
		for x in count:
			var at := center + Vector2(x, y) * 0.05 - Vector2.ONE * half
			var change := Vector2(_ground(at), _drawn(at)) - Vector2.ONE
			up += change.max(Vector2.ZERO)
			down += (-change).max(Vector2.ZERO)
	return up / down

## Report how far the two representations are apart around the stamps.
func _compare(title: String) -> void:
	var sum := 0.0
	var worst := 0.0
	var where := Vector2.ZERO
	var count := 0
	for y in range(-56, 57):
		for x in range(-56, 57):
			var at := Vector2(x, y) * 0.25
			# Average the atlas over a cell. The collision cannot hold finer detail.
			var drawn := 0.0
			for v in 3:
				for u in 3:
					drawn += _drawn(at + Vector2(u - 1, v - 1) * 0.08) / 9.0
			var error := absf(drawn - _ground(at))
			if error > 0.002:
				sum += error * error
				count += 1
			if error > worst:
				worst = error
				where = at
	var rms := sqrt(sum / maxi(count, 1))
	print("PHYSICAL %s: %d changed samples differ, RMS %.3f m, worst %.3f m at %s" % [title, count, rms, worst, where])
	_check(rms < 0.1, "Atlas and collision agree after " + title)

func _check(condition: bool, text: String) -> void:
	if not condition:
		failures += 1
		print("PHYSICAL FAILED ", text)

## Median and worst cost of eight walkers and a crater every half second, on the main thread and the GPU.
func _measure() -> void:
	field.use_thread = true
	for physical: bool in [false, true]:
		field.physical = physical
		gpu.physical = physical
		SnowSurfaceManager.reset_all_snow(START)
		var surface := PackedFloat32Array()
		var atlas_cpu := PackedFloat32Array()
		var atlas_gpu := PackedFloat32Array()
		for frame in 240:
			for walker in 8:
				if frame % 3 == walker % 3:
					field.compress_by_depth(Vector3(-20 + frame * 0.1, 0, walker * 5 - 18), 0.85, 1.7)
			if frame % 30 == 0:
				field.dig_crater(Vector3(frame * 0.1 - 12, 0, frame * 0.1), 5.0, 1.0)
			var start := Time.get_ticks_usec()
			field._physics_process(1.0 / 60.0)
			var middle := Time.get_ticks_usec()
			gpu.rd.capture_timestamp("snow start")
			gpu._process(1.0 / 60.0)
			gpu.rd.capture_timestamp("snow end")
			surface.append((middle - start) / 1000.0)
			atlas_cpu.append((Time.get_ticks_usec() - middle) / 1000.0)
			await get_tree().process_frame
			# A covered window draws nothing, and the timestamps would pile up.
			RenderingServer.force_draw(false)
			var times := {}
			for i: int in gpu.rd.get_captured_timestamps_count():
				times[gpu.rd.get_captured_timestamp_name(i)] = gpu.rd.get_captured_timestamp_gpu_time(i)
			if times.has("snow start") and times.has("snow end"):
				atlas_gpu.append((times["snow end"] - times["snow start"]) / 1000000.0)
		var line := "PHYSICAL cost ms, physical %s:" % physical
		for part: Array in [["collision main thread", surface], ["atlas main thread", atlas_cpu], ["atlas GPU", atlas_gpu]]:
			var samples: PackedFloat32Array = part[1]
			samples.sort()
			if not samples.is_empty():
				line += " %s %.2f / %.2f / %.2f," % [part[0], samples[samples.size() / 2], samples[samples.size() * 95 / 100], samples[-1]]
		print(line, " median / 95% / worst")

## Every way the game removes or adds snow, with the sizes it uses. See the callers of [SnowSurface].
## One metre of snow lies on the ground at height 0, or 1.6 m where the edit cannot reach deeper. Edits run during the first frames, like a real event.
func _sources() -> void:
	field.physical = true
	gpu.physical = true
	var here := Vector3.ZERO
	var walk := func(frame: int) -> Vector3: return Vector3(frame * 0.1 - 3.0, 0, 0)
	# Name, frames it lasts, edit per frame.
	var sources: Array[Array] = [
		["footprints", 60, func(f: int) -> void:
			if f % 20 == 0: field.compress_to_height(walk.call(f), -0.1, 0.7)],
		["walk trail", 60, func(f: int) -> void: field.stamp_trail(walk.call(f), 0.0)],
		["crouch trail", 60, func(f: int) -> void: field.stamp_trail(walk.call(f), 0.0, false, true)],
		["kick", 1, func(_f: int) -> void:
			for i in range(1, 6): field.compress_to_height(Vector3(i * 0.42, 0, 0), 0.07 * i - 0.1, 0.85)],
		["scoop", 1, func(_f: int) -> void: field.compress_to_height(here, 0.3, 6.0, 0, 0.0)],
		["ragdoll", 90, func(f: int) -> void:
			for i in 6: field.compress_to_height(Vector3(f * 0.02 + i * 0.3 - 1.0, 0, (i % 3) * 0.3), 0.15, 2.0)],
		["landing 11 m/s", 1, func(_f: int) -> void: field.dig_crater(Vector3(0, 1, 0), 1.43, 1.0)],
		["landing 25 m/s", 1, func(_f: int) -> void: field.dig_crater(Vector3(0, 1, 0), 7.4, 1.0)],
		["landing 52 m/s", 1, func(_f: int) -> void: field.dig_crater(Vector3(0, 1, 0), 32.0, 1.0)],
		["Snowball", 1, func(_f: int) -> void: field.dig_crater(Vector3(0, 1, 0), 4.8, -1.4, true)],
		["Birdball", 1, func(_f: int) -> void: field.dig_crater(Vector3(0, 1, 0), 18.0, -8.0, true)],
		["Snowcannon", 1, func(_f: int) -> void: field.dig_crater(Vector3(0, 1, 0), 20.0, 2.0)],
		["Blizzardball crater", 1, func(_f: int) -> void: field.dig_crater(Vector3(0, 1, 0), 10.0, 0.5)],
		["Blizzardball with cloud", 300, func(f: int) -> void:
			if f == 0: field.dig_crater(Vector3(0, 1, 0), 10.0, 0.5)
			field.add_snow(here, 13.0, 0.02)],
		["Stormball", 1, func(_f: int) -> void: field.add_snow(here, 7.0, 13.0)],
		["Stormball twice", 21, func(f: int) -> void:
			if f % 20 == 0: field.add_snow(here, 7.0, 13.0)],
		["Diggerball", 10, func(f: int) -> void:
			for i in 2: field.dig_path(Vector3(f + i * 0.5 - 5.0, 0.8, 0), -1.2, 4.0)],
	]
	for source in sources:
		var deep: bool = source[0] in ["walk trail", "Blizzardball crater"]
		SnowSurfaceManager.reset_all_snow(0.8 if deep else START)
		gpu.publish_initial_atlas()
		var before := _volume_ground()
		var batches := PackedFloat32Array()
		var main := 0.0
		var times_gpu := PackedFloat32Array()
		var rest := 0
		for frame: int in source[1] + 90:
			if frame < source[1]:
				source[2].call(frame)
			var start := Time.get_ticks_usec()
			field.path_pause += 1.0 / 60.0
			if not field.queued_edits.is_empty() or not field.loose_cells.is_empty() or not field.waiting_cells.is_empty():
				field.use_thread = false
				field._start_chunk_workers()
				batches.append((Time.get_ticks_usec() - start) / 1000.0)
				rest = frame
			start = Time.get_ticks_usec()
			gpu.rd.capture_timestamp("snow start")
			gpu._process(1.0 / 60.0)
			gpu.rd.capture_timestamp("snow end")
			main = maxf(main, (Time.get_ticks_usec() - start) / 1000.0)
			await get_tree().process_frame
			RenderingServer.force_draw(false)
			var stamps := {}
			for i: int in gpu.rd.get_captured_timestamps_count():
				stamps[gpu.rd.get_captured_timestamp_name(i)] = gpu.rd.get_captured_timestamp_gpu_time(i)
			if stamps.has("snow start") and stamps.has("snow end"):
				times_gpu.append((stamps["snow end"] - stamps["snow start"]) / 1000000.0)
		field.publish_collision_now()
		while not gpu.tile_life.is_empty() or gpu.settle_frames_left > 0:
			gpu._process(1.0 / 60.0)
			await get_tree().process_frame
		atlas = gpu.rd.texture_get_data(gpu.displayed_atlas_texture, 0)
		var low := Vector2(9, 9)
		var high := Vector2.ZERO
		for y in range(-88, 89):
			for x in range(-88, 89):
				var at := Vector2(x, y) * 0.25
				var here_now := Vector2(_ground(at), _drawn(at))
				low = low.min(here_now)
				high = high.max(here_now)
		batches.sort()
		times_gpu.sort()
		var after := _volume_ground()
		print("SOURCE %-24s low %.2f/%.2f m, peak %.2f/%.2f m, volume %+.1f m3 | worker ms %.1f median %.1f worst, rests after frame %d | GPU ms %.2f median %.2f worst, atlas main %.2f" % [source[0],
				low.x, low.y, high.x, high.y, after - before, batches[batches.size() / 2], batches[-1], rest,
				times_gpu[times_gpu.size() / 2], times_gpu[-1], main])
		if source[0].contains("ball with") or source[0].begins_with("Storm"):
			_check(after > before, "%s adds snow" % source[0])
		else:
			_check(after < before, "%s removes snow" % source[0])
			_check(maxf(high.x, high.y) < (1.6 if deep else 1.0) + 0.6, "%s leaves no towers" % source[0])
		_compare(source[0])

#region other values
# ============ MAIN: every set of values keeps the rules ============

## Walls of the course: the middle of each, by the distance between the stamps on both sides of it. They run along Z.
const WALLS: Dictionary[float, Vector2] = {0.3: Vector2(-10, -9), 1.0: Vector2(-3, -9), 2.0: Vector2(-8, -1), 5.0: Vector2(6, -3)}
const CRATER := Vector2(-6, 8)
## The trail runs along X from here.
const TRAIL := Vector2(1, 8)

## Whatever the values, volume never grows, the snow comes to rest, and picture and collision agree. A swap back to null
## gives exactly the snow from before.
func _values() -> void:
	field.physical = true
	gpu.physical = true
	field.use_thread = false
	var before := await _try_values("before", null)
	var sets := _value_sets()
	for title in sets:
		await _try_values(title, sets[title])
	var after := await _try_values("after", null)
	_check(before.heights == after.heights, "Normal snow is the same after a swap")
	SnowSurfaceManager.set_physics_values()

## Sets to try, by name: far from normal snow in each direction. Games can override this with their own. Piles that are
## high, narrow and steep at once are drawn smoother than the coarser collision, and then the comparison fails.
func _value_sets() -> Dictionary[String, SnowPhysicsValues]:
	var loose := SnowPhysicsValues.new()
	loose.stable_slope = 0.6
	loose.narrow_slope = 0.3
	loose.narrow_start = 0.1
	loose.narrow_full = 0.3
	loose.slide_keep = 1.0
	var firm := SnowPhysicsValues.new()
	firm.displaced_share = 0.55
	firm.crater_share = 0.4
	firm.rim_width = 0.7
	firm.stable_slope = 2.0
	firm.narrow_slope = 1.0
	firm.narrow_start = 0.5
	firm.narrow_full = 1.0
	var brittle := SnowPhysicsValues.new()
	brittle.displaced_share = 0.1
	brittle.narrow_start = 0.05
	brittle.narrow_full = 0.2
	brittle.slide_keep = 0.0
	return {"loose": loose, "firm": firm, "brittle": brittle}

## Run the course with one set of values and check the rules. Returns what the snow looks like afterwards: heights of the
## walls [code]tops[/code] and of the snow at their feet [code]feet[/code] in metres, by the gap of [constant WALLS], the
## highest [code]rim[/code] around the crater, the change of the [code]volume[/code] in cubic metres, the milliseconds of
## all batches [code]ms[/code] and of the slowest one [code]worst[/code], and the collision [code]heights[/code].
func _try_values(title: String, values: SnowPhysicsValues) -> Dictionary:
	SnowSurfaceManager.set_physics_values(values)
	_reset()
	var full := _volume_ground()
	_course()
	var last := full
	var grown := 0.0
	var spent := 0.0
	var worst := 0.0
	var rest := 0
	var frame := 0
	while frame < 600 and (frame < 5 or not field.loose_cells.is_empty() or not field.waiting_cells.is_empty()
			or not gpu.settling.is_empty() or not gpu.waiting_tiles.is_empty()):
		field.path_pause += 1.0 / 60.0
		var start := Time.get_ticks_usec()
		if not field.queued_edits.is_empty() or not field.loose_cells.is_empty() or not field.waiting_cells.is_empty():
			field._start_chunk_workers()
			var took := (Time.get_ticks_usec() - start) / 1000.0
			spent += took
			worst = maxf(worst, took)
			rest = frame
			field.publish_collision_now()
			var now := _volume_ground()
			grown = maxf(grown, now - last)
			last = now
		gpu._process(1.0 / 60.0)
		if frame % 10 == 0:
			await get_tree().process_frame
		frame += 1
	_check(frame < 600, "The snow comes to rest with the values " + title)
	field.publish_collision_now()
	while not gpu.tile_life.is_empty() or gpu.settle_frames_left > 0:
		gpu._process(1.0 / 60.0)
		await get_tree().process_frame
	atlas = gpu.rd.texture_get_data(gpu.displayed_atlas_texture, 0)
	# Sums of half a million floats differ in the last digits.
	_check(grown < 0.01, "Sliding adds no volume with the values %s, %.4f m3" % [title, grown])
	var drawn := _volume(Vector2.ZERO, 16.0)
	_check(drawn.y < 32.0 * 32.0 and drawn.x < 33.0 * 33.0, "The atlas gains no volume with the values " + title)
	_compare("values " + title)
	var result := {"tops": {}, "feet": {}, "drawn_tops": {}, "rim": 0.0, "volume": last - full, "ms": spent, "worst": worst, "heights": field.published_heights.duplicate()}
	for gap in WALLS:
		result.tops[gap] = _ground(WALLS[gap])
		result.drawn_tops[gap] = _drawn(WALLS[gap])
		result.feet[gap] = _ground(WALLS[gap] + Vector2(gap * 0.5 + 0.6, 0))
	for i in 60:
		result.rim = maxf(result.rim, _ground(CRATER + Vector2(0, i * 0.1)))
	print("VALUES %-8s tops %s, drawn %s, feet %s, rim %.2f m, volume %.1f m3 | batches %.0f ms, worst %.1f ms, collision rests after frame %d, atlas after %d" % [title,
			_metres(result.tops), _metres(result.drawn_tops), _metres(result.feet), result.rim, result.volume, spent, worst, rest, frame])
	return result

## Walls of several widths, a crater and a walked trail, all at once.
func _course() -> void:
	for gap in WALLS:
		for side: float in [-1.0, 1.0]:
			for z in 9:
				field.compress_by_depth(Vector3(WALLS[gap].x + side * (gap * 0.5 + 0.6), 0, WALLS[gap].y + (z - 4) * 0.5), 1.0, 2.4)
	field.dig_crater(Vector3(CRATER.x, 1, CRATER.y), 5.0, 1.0)
	for i in 40:
		field.compress_by_depth(Vector3(TRAIL.x + i * 0.25, 0, TRAIL.y), 0.85, 1.7)

func _metres(by_gap: Dictionary) -> String:
	return "/".join(by_gap.values().map(func(height: float) -> String: return "%.2f" % height))
#endregion

## Total collision volume of the field.
func _volume_ground() -> float:
	var sum := 0.0
	for height in field.published_heights:
		sum += height
	return sum * field.spacing * field.spacing

## Save a view of the last scenario when an output folder was given.
func _pictures() -> void:
	var folder := _argument("out")
	if folder.is_empty():
		return
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-28, 50, 0)
	sun.shadow_enabled = true
	add_child(sun)
	var camera := Camera3D.new()
	add_child(camera)
	camera.make_current()
	for physical: bool in [false, true]:
		field.physical = physical
		gpu.physical = physical
		await _run(_fight)
		for view: Array in [["far", Vector3(0, 9, 13), Vector3.ZERO], ["near", Vector3(0, 2.6, 8), Vector3(0, 0.5, 1)]]:
			camera.look_at_from_position(view[1], view[2])
			for i in 20:
				gpu._process(1.0 / 60.0)
				await get_tree().process_frame
			await RenderingServer.frame_post_draw
			get_viewport().get_texture().get_image().save_png(folder.path_join("snow_%s_%s.png" % [view[0], "physical" if physical else "plain"]))
		# Ball craters at their real sizes: Snowball and Snowcannon behind, a Diggerball trench in front.
		SnowSurfaceManager.reset_all_snow(START)
		gpu.publish_initial_atlas()
		field.dig_crater(Vector3(-9, 1, -3), 4.8, -1.4, true)
		field.dig_crater(Vector3(5, 1, -5), 20.0, 2.0)
		for i in 20:
			field.compress_to_height(Vector3(i * 0.5 - 5.0, 0.8, 5), -1.2, 4.0)
		camera.look_at_from_position(Vector3(0, 7, 17), Vector3(0, 0, -1))
		for i in 200:
			gpu._process(1.0 / 60.0)
			await get_tree().process_frame
		await RenderingServer.frame_post_draw
		get_viewport().get_texture().get_image().save_png(folder.path_join("snow_craters_%s.png" % ("physical" if physical else "plain")))
