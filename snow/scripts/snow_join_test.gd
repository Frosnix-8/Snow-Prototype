extends Node3D
## Checks that fields which overlap a little at the same height act as one when something digs across their join.
##
## Two joined fields receive the edits of the game, always through the first of them as callers do. A single larger field
## receives the same edits, and the snow of both must look and carry alike. Straight, turned and rounded joins are
## checked, with plain and with physical snow.[br]
## It needs a rendering device. Add [code]-- part=checks[/code], [code]paths[/code] or [code]cost[/code] to run one part.

const Field := preload("../scenes/unified_snow.tscn")
## Compression before the edits, so the snow starts one metre deep.
const START := 0.5
## Atlas texels per square metre. Arenas use the same.
const TEXELS_PER_M2 := 455.0
## The single field lies this far away from the joined ones, in metres.
const REFERENCE_AT := Vector3(0, 0, 100)
## Places are compared in this range around the join, in metres, and this far apart.
const RANGE_M := 6.0
const STEP_M := 0.125
## A place counts when it lies at least this far inside one of the fields, in metres. The snow of a field drops to its
## base closer to the border.
const EDGE_M := 0.25
## Turned fields sample a slope at other places than the single field. Heights may therefore differ as much as the single
## field does within this many metres, for the collision and for the atlas.
const SAMPLE_M := Vector2(0.18, 0.05)
## Differences below this, in metres, are not looked at closer.
const FINE_ERROR := 0.01
## Largest height difference to the single field in metres, for the collision and for the atlas. The collision holds a
## footprint in only a few samples, which a turned field takes at other places.
const PLAIN_ERROR := Vector2(0.08, 0.05)
## The same with physical snow. A field piles up only the snow it lost itself, so rims near a join differ a little.
const PHYSICAL_ERROR := Vector2(0.2, 0.1)
## Largest share by which the snow in the compared range may differ from the single field with physical snow.
const VOLUME_ERROR := 0.02

## Width in metres of the path that a Diggerball presses, path_width in Snowball.json of the game.
const PATH_WIDTH := 4.0
## Fields under a Diggerball path, as place and size in metres, and the ends of the path of the middle of the ball.
const PATHS := {
	"one field, ball outside of it": [[Vector3(-5, 0, 0), Vector2(10, 16)], Vector3(0.5, 2.3, -6), Vector3(0.5, 2.3, 6)],
	"joined, ball outside the first": [[Vector3(-5, 0, 0), Vector2(10, 16), Vector3(4.9, 0, 0), Vector2(10, 16)],
			Vector3(0.5, 2.3, -6), Vector3(0.5, 2.3, 6)],
	"gap of 1 m, ball in the gap": [[Vector3(-5, 0, 0), Vector2(10, 16), Vector3(6, 0, 0), Vector2(10, 16)],
			Vector3(0.5, 2.3, -6), Vector3(0.5, 2.3, 6)],
	"gap wider than the ball": [[Vector3(-5, 0, 0), Vector2(10, 16), Vector3(10, 0, 0), Vector2(10, 16)],
			Vector3(-3, 2.3, -6), Vector3(9, 2.3, 6)],
	"corner of four": [[Vector3.ZERO, Vector2(24, 24), Vector3(23.5, 0, 0), Vector2(24, 24), Vector3(0, 0, 23.5), Vector2(24, 24),
			Vector3(23.5, 0, 23.5), Vector2(24, 24)], Vector3(6, 2.3, 7), Vector3(18, 2.3, 17)],
	"two floors of two fields": [[Vector3(-5, 0, 0), Vector2(10, 16), Vector3(4.9, 0, 0), Vector2(10, 16), Vector3(-5, 1, 2), Vector2(10, 8),
			Vector3(4.9, 1, 2), Vector2(10, 8)], Vector3(-6.2, 2.3, -4.1), Vector3(6, 2.3, 6)],
}

## Position, turn in degrees and corner radius of the second field per kind of join. The first field ends at x = 0.25.
const JOINS := {
	"straight": [Vector3(7.75, 0, 0), 0.0, 0.0],
	"turned": [Vector3(6.5, 0.01, 0), 20.0, 0.0],
	"rounded": [Vector3(7.25, 0, 0), 0.0, 2.0],
}

## Holds the fields of the current case. They enter the tree together, because the first one plans the atlas for all.
var _fields := Node3D.new()
var _gpu: Node
var _failures := 0
## Displayed atlas as half floats, read back after the last run.
var _atlas := PackedByteArray()
var _first: SnowSurface
var _second: SnowSurface
## A field above the join. Nothing may reach it.
var _above: SnowSurface
var _reference: SnowSurface

func _ready() -> void:
	_gpu = SnowComputeManager
	_gpu.set_process(false)
	var parts: Dictionary[String, Callable] = {"checks": _check_joins, "paths": _check_paths, "cost": _measure_cost}
	var wanted := ""
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with("part="):
			wanted = argument.trim_prefix("part=")
	for title in parts:
		if wanted.is_empty() or wanted == title:
			await parts[title].call()
	print("Snow join checks passed" if _failures == 0 else "Snow join checks FAILED: %d" % _failures)
	get_tree().quit(mini(_failures, 1))

#region Joined fields against a single one
# ============ MAIN: compare every join with a single field ============

func _check_joins() -> void:
	for join: String in JOINS:
		await _make_fields(join)
		for physical: bool in [false, true]:
			for edit: String in _edits():
				await _run(_edits()[edit], physical)
				_compare("%s, %s, %s" % [join, "physical" if physical else "plain", edit], physical)
		await _free_fields()

## Every kind of edit that the game makes, as a function of the field it calls and the middle of its marks.
func _edits() -> Dictionary[String, Callable]:
	var edits: Dictionary[String, Callable] = {
		"crater": func(field: SnowSurface, at: Vector3) -> void: field.dig_crater(at, 5.0, 1.0),
		"trail": func(field: SnowSurface, at: Vector3) -> void:
			for i in 20:
				field.stamp_trail(at + Vector3(i * 0.3 - 3.0, 0, 0), SnowSurface.NO_CONTACT_HEIGHT, false, true),
		"footprints": func(field: SnowSurface, at: Vector3) -> void:
			for i in 7:
				field.compress_to_height(at + Vector3(i * 0.7 - 2.1, 0, (i % 2) * 0.3), at.y - 0.1, 0.7),
		"scoop": func(field: SnowSurface, at: Vector3) -> void:
			field.compress_to_height(at + Vector3.UP, at.y + 0.3, 3.0, SnowSurface.StampMode.BOTH, 0.0),
		"added snow": func(field: SnowSurface, at: Vector3) -> void:
			for i in 60:
				field.add_snow(at, 5.0, 0.2),
	}
	edits["dug path"] = func(field: SnowSurface, at: Vector3) -> void:
		for i in 25:
			_dig(at + Vector3(i * 0.5 - 6.0, 2.3, i * 0.2 - 2.4), [_reference] if field == _reference else [_first, _second])
	# Craters that end near the join, where one field may see no more of them than the rim.
	for aside: float in [2.4, 2.0, 1.7, 1.4]:
		edits["crater %.1f m aside" % aside] = func(field: SnowSurface, at: Vector3) -> void:
			field.dig_crater(at - Vector3(aside, 0, 0), 3.4, 1.0)
	return edits

## Press one step of a Diggerball path as the game does, in _dig_path of snowball4.gd. [param point] is the middle of the
## ball. Only the listed fields can be called.
func _dig(point: Vector3, fields: Array) -> void:
	var reached := SnowSurfaceManager.get_surfaces_in_radius(point, PATH_WIDTH * 0.5)
	reached.assign(reached.filter(func(field: SnowSurface) -> bool: return field in fields))
	for field in SnowSurfaceManager.get_separate_surfaces(reached, point, PATH_WIDTH):
		field.dig_path(point, point.y - PATH_WIDTH * 0.5, PATH_WIDTH)

func _make_fields(join: String) -> void:
	var form: Array = JOINS[join]
	_first = _make_field(Vector3(-7.75, 0, 0), Vector2(16, 16), 0.0, form[2])
	_second = _make_field(form[0], Vector2(16, 16), form[1], form[2])
	_above = _make_field(Vector3(0, 0.1, 0), Vector2(8, 8), 0.0, 0.0)
	_reference = _make_field(REFERENCE_AT, Vector2(32, 16), 0.0, 0.0)
	await _enter_fields()

func _make_field(place: Vector3, metres: Vector2, turn: float, radius: float) -> SnowSurface:
	var field := Field.instantiate()
	field.use_thread = false
	field.metres = metres
	field.corner_radius = radius
	field.texels_per_square_metre = TEXELS_PER_M2
	field.snap_border = true
	field.position = place
	field.rotation_degrees.y = turn
	_fields.add_child(field)
	return field

func _enter_fields() -> void:
	add_child(_fields)
	for field in _fields.get_children():
		field.set_physics_process(false)
		_check(not field.allocation_failed, "The atlas has room for every field")
	await get_tree().process_frame

func _free_fields() -> void:
	_fields.free()
	_fields = Node3D.new()
	await get_tree().process_frame

## Reset, edit the joined fields and the single one, and wait until everything rests.
func _run(edit: Callable, physical: bool) -> void:
	_gpu.physical = physical
	for field in SnowSurfaceManager.surfaces:
		field.physical = physical
	SnowSurfaceManager.reset_all_snow(START)
	_gpu.publish_initial_atlas()
	edit.call(_first, Vector3.ZERO)
	edit.call(_reference, REFERENCE_AT)
	for frame in 150:
		for field in SnowSurfaceManager.surfaces:
			if field.batch == null and physical:
				field._start_chunk_workers()
			field._physics_process(1.0 / 60.0)
		_gpu._process(1.0 / 60.0)
		if frame % 30 == 0:
			await get_tree().process_frame
	for field in SnowSurfaceManager.surfaces:
		field.publish_collision_now()
	while not _gpu.tile_life.is_empty() or _gpu.settle_frames_left > 0:
		_gpu._process(1.0 / 60.0)
		await get_tree().process_frame
	_atlas = _gpu.rd.texture_get_data(_gpu.displayed_atlas_texture, 0)

## Compare heights and volume around the join. Collision comes first in every pair, then the atlas.
func _compare(title: String, physical: bool) -> void:
	var worst := Vector2.ZERO
	var where := Vector2.ZERO
	var volume := Vector2.ZERO
	var expected := Vector2.ZERO
	var changed := 0.0
	var count := int(RANGE_M * 2.0 / STEP_M)
	for y in count + 1:
		for x in count + 1:
			var at := Vector3(x * STEP_M - RANGE_M, 0, y * STEP_M - RANGE_M)
			var here := _heights(at)
			if here.x < 0.0:
				continue
			var there := Vector2(_ground(_reference, at + REFERENCE_AT), _drawn(_reference, at + REFERENCE_AT))
			var error := (here - there).abs()
			if error.x > FINE_ERROR or error.y > FINE_ERROR:
				error = _error_nearby(here, at + REFERENCE_AT)
			if error.x > worst.x:
				where = Vector2(at.x, at.z)
			worst = worst.max(error)
			volume += here
			expected += there
			changed = maxf(changed, absf(there.x - (1.0 - START) * 2.0))
	var share := (volume / expected - Vector2.ONE).abs()
	print("JOIN %-37s worst %.3f m collision at %s, %.3f m atlas, volume %.2f %% and %.2f %% off" % [title, worst.x, where, worst.y,
			share.x * 100.0, share.y * 100.0])
	var limit: Vector2 = PHYSICAL_ERROR if physical else PLAIN_ERROR
	_check(changed > 0.1, title + ": the edit leaves a mark")
	_check(worst.x <= limit.x and worst.y <= limit.y, title + ": the join looks like one field")
	_check(share.x <= VOLUME_ERROR and share.y <= VOLUME_ERROR, title + ": as much snow as in one field")
	_check(absf(_ground(_above, _above.position) - (1.0 - START) * 2.0) < 0.001, title + ": the field above is untouched")

## How far heights lie outside of what the single field has around a place, in metres.
func _error_nearby(heights: Vector2, at: Vector3) -> Vector2:
	var low := Vector2.INF
	var high := -Vector2.INF
	for z in range(-1, 2):
		for x in range(-1, 2):
			var way := Vector3(x, 0, z)
			var there := Vector2(_ground(_reference, at + way * SAMPLE_M.x), _drawn(_reference, at + way * SAMPLE_M.y))
			low = low.min(there)
			high = high.max(there)
	return (low - heights).max(heights - high).max(Vector2.ZERO)

## Heights of the joined snow at a place, or -1 outside of it. The higher field is the one that shows and carries.
func _heights(at: Vector3) -> Vector2:
	var heights := -Vector2.ONE
	for field: SnowSurface in [_first, _second]:
		if _depth_inside(field, at) >= EDGE_M:
			heights = heights.max(Vector2(_ground(field, at), _drawn(field, at)) + Vector2.ONE * field.position.y)
	return heights

## Distance in metres from a place to the border of a field, negative outside.
func _depth_inside(field: SnowSurface, at: Vector3) -> float:
	var local := field.to_local(at)
	var radius: float = field.corner_radius
	var beyond := Vector2(local.x, local.z).abs() - field.half_extents() + Vector2.ONE * radius
	return radius - beyond.max(Vector2.ZERO).length() - minf(maxf(beyond.x, beyond.y), 0.0)

## Collision height in metres above the field, between its samples.
func _ground(field: SnowSurface, at: Vector3) -> float:
	var local := field.to_local(at)
	var cell: Vector2 = (Vector2(local.x, local.z) + field.half_extents()) / field.spacing
	var corner := Vector2i(cell).clamp(Vector2i.ZERO, field.cells - Vector2i.ONE)
	var part := cell - Vector2(corner)
	var row: int = field.cells.x + 1
	var first: int = corner.y * row + corner.x
	var heights: PackedFloat32Array = field.published_heights
	return lerpf(lerpf(heights[first], heights[first + 1], part.x), lerpf(heights[first + row], heights[first + row + 1], part.x), part.y)

## Atlas height in metres above the field.
func _drawn(field: SnowSurface, at: Vector3) -> float:
	var uv: Vector2 = field.local_to_atlas_uv(field.world_to_surface_uv(at))
	var pixel := Vector2i(uv * _gpu.atlas_resolution).clamp(field.pixels.position, field.pixels.end - Vector2i.ONE)
	return (1.0 - clampf(_atlas.decode_half(2 * (pixel.y * _gpu.atlas_resolution + pixel.x)) - _gpu.snowfall_offset, 0.0, 1.0)) * 2.0

func _check(condition: bool, text: String) -> void:
	if not condition:
		_failures += 1
		print("JOIN FAILED ", text)

#endregion
#region Diggerball paths
# ============ MAIN: a path reaches every field once ============

## Dig a path over every layout of [constant PATHS], with the fields listed in several orders as peers may have them. The
## snow must be the one that every field has after exactly one stamp of its own per step.
func _check_paths() -> void:
	for title: String in PATHS:
		var form: Array = PATHS[title]
		for i in range(0, form[0].size(), 2):
			_make_field(form[0][i], form[0][i + 1], 0.0, 0.0)
		await _enter_fields()
		var order := SnowSurfaceManager.surfaces.duplicate()
		for physical: bool in [false, true]:
			var expected := await _dig_all(order, form, physical, _dig_each)
			_check(expected != await _dig_all(order, form, physical, func(_point: Vector3, _fields: Array) -> void: pass), title + ": the path leaves a mark")
			for turn in order.size():
				for backwards: bool in [false, true]:
					SnowSurfaceManager.surfaces.assign(order.slice(turn) + order.slice(0, turn))
					if backwards:
						SnowSurfaceManager.surfaces.reverse()
					var found := await _dig_all(order, form, physical, _dig)
					_check(found == expected, "%s, %s, order %d%s: every field gets each stamp once" % [title,
							"physical" if physical else "plain", turn, " backwards" if backwards else ""])
			print("JOIN PATH %-31s %s" % [title, "physical" if physical else "plain"])
			SnowSurfaceManager.surfaces.assign(order)
		await _free_fields()

## Dig a path from fresh snow with [param step], which gets the middle of the ball and the fields. Returns the
## collision heights of all fields in the order of [param fields], and the number of stamps for the atlas at the end.
func _dig_all(fields: Array, form: Array, physical: bool, step: Callable) -> PackedFloat32Array:
	_gpu.physical = physical
	for field: SnowSurface in fields:
		field.physical = physical
	SnowSurfaceManager.reset_all_snow(START)
	_gpu.pending_stamps.clear()
	for i in 13:
		step.call(form[1].lerp(form[2], i / 12.0), fields)
	var found := PackedFloat32Array()
	var stamps: int = _gpu.pending_stamps.size()
	for tick in 60:
		for field: SnowSurface in fields:
			field._physics_process(1.0 / 60.0)
	for field: SnowSurface in fields:
		field.publish_collision_now()
		found.append_array(field.published_heights)
	found.append(stamps)
	_gpu.pending_stamps.clear()
	await get_tree().process_frame
	return found

## The expected snow: stamp each field that the ball reaches by itself.
func _dig_each(point: Vector3, _fields: Array) -> void:
	for field in SnowSurfaceManager.get_surfaces_in_radius(point, PATH_WIDTH * 0.5):
		var low := point.y - PATH_WIDTH * 0.5 - field.position.y
		field._stamp_here(point, PATH_WIDTH, clampf(1.0 - low / SnowSurface.SNOW_MAX_HEIGHT, 0.0, 1.0), SnowSurface.StampMode.BOTH, false,
				field.Physics.current.displaced_share, 0.0, true)

#endregion
#region Cost
# ============ MAIN: time one stamp ============

## Time a stamp of one field by itself, as it was before stamps spread, and the same stamp when other fields exist.
func _measure_cost() -> void:
	const STAMPS := 2000
	# Name, number of other fields, place of the first of them.
	for case: Array in [["one field", 0, Vector3.ZERO], ["a field above", 1, Vector3(0, 5, 0)], ["31 level fields far away", 31, Vector3(20, 0, 0)],
			["a joined field", 1, Vector3(7.5, 0, 0)]]:
		_first = _make_field(Vector3.ZERO, Vector2(8, 8), 0.0, 0.0)
		for i: int in case[1]:
			_make_field(case[2] + Vector3(i * 9, 0, 0), Vector2(8, 8), 0.0, 0.0)
		await _enter_fields()
		SnowSurfaceManager.reset_all_snow(START)
		var alone := INF
		var spread := INF
		for round in 7:
			alone = minf(alone, _time_stamps(STAMPS, _first._stamp_here))
			spread = minf(spread, _time_stamps(STAMPS, _first._spread_stamp))
		print("JOIN COST %-26s %.2f us per stamp, %.2f us for one field alone" % [case[0], spread, alone])
		await _free_fields()

## Microseconds per call. The queues are emptied afterwards, so nothing is drawn.
func _time_stamps(count: int, stamp: Callable) -> float:
	var start := Time.get_ticks_usec()
	for i in count:
		stamp.call(Vector3(3.9, 0, 0), 0.7, 0.4, SnowSurface.StampMode.BOTH, false, 0.0, 0.0)
	var time := float(Time.get_ticks_usec() - start) / count
	for field in SnowSurfaceManager.surfaces:
		field.queued_edits.clear()
	_gpu.pending_stamps.clear()
	return time

#endregion
